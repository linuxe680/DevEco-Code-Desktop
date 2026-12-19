import Foundation

@MainActor
final class ToolingStore: ObservableObject {
    @Published private(set) var skills: [SkillInfo] = []
    @Published private(set) var agents: [AgentInfo] = []
    @Published private(set) var mcpStatus: [String: MCPStatus] = [:]
    @Published private(set) var capabilities = ExperimentalCapabilities(backgroundSubagents: nil)
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    private var api: APIClient?
    private var loadTask: Task<Void, Never>?
    private var generation = 0
    private var directory: String?
    private var workspace: String?
    /// Identity of the in-flight `loadTask`. `load()` bumps `generation`
    /// itself, so the task cannot recognise itself by that counter.
    private var loadTaskID: UUID?

    func connect(baseURL: URL) {
        if let api, api.baseURL == baseURL, loadTask != nil { return }
        // A response from the previous server must not repopulate this one.
        generation &+= 1
        loadTask?.cancel()
        loadTask = nil
        // Same for state that is already published: while the new server's
        // `load()` is in flight, the old workspace's skills/agents must not
        // stay visible (and selectable). `directory`/`workspace` are kept —
        // the caller re-applies the location via `configureLocation` right
        // after connect.
        if let current = api, current.baseURL != baseURL {
            skills = []
            agents = []
            mcpStatus = [:]
            errorMessage = nil
            isLoading = false
        }
        api = APIClient(baseURL: baseURL)
        startTrackedLoad()
    }

    func configureLocation(directory: String?, workspace: String?) {
        let changed = self.directory != directory || self.workspace != workspace
        self.directory = directory
        self.workspace = workspace
        guard changed, api != nil else { return }
        // A project switch must invalidate the fetch already running for the
        // previous location; its skills/agents belong to another workspace —
        // and the published ones must go too, before the new fetch lands.
        generation &+= 1
        loadTask?.cancel()
        skills = []
        agents = []
        mcpStatus = [:]
        errorMessage = nil
        isLoading = false
        startTrackedLoad()
    }

    /// Starts a load that clears `loadTask` when it finishes.
    ///
    /// Comparing `generation` here never worked: `load()` increments it on
    /// entry, so the guard was always false and `loadTask` stayed non-nil for
    /// the lifetime of the store — making every later `connect` to the same
    /// URL look like a load already in progress.
    private func startTrackedLoad() {
        let taskID = UUID()
        loadTaskID = taskID
        loadTask = Task { [weak self] in
            await self?.load()
            guard let self, self.loadTaskID == taskID else { return }
            self.loadTask = nil
            self.loadTaskID = nil
        }
    }

    private var locationQuery: [String: String] {
        APIClient.locationQuery(directory: directory, workspace: workspace)
    }

    func disconnect() {
        generation &+= 1
        loadTask?.cancel()
        loadTask = nil
        loadTaskID = nil
        api = nil
        directory = nil
        workspace = nil
        skills = []
        agents = []
        mcpStatus = [:]
        capabilities = ExperimentalCapabilities(backgroundSubagents: nil)
        isLoading = false
        errorMessage = nil
    }

    /// Test seam: when set, `load()` takes its lane results from here instead
    /// of the network (no APIClient mocking infrastructure exists).
    struct Lanes {
        var skills: Result<[SkillInfo], Error>
        var agents: Result<[AgentInfo], Error>
        var mcp: Result<[String: MCPStatus], Error>
        var capabilities: Result<ExperimentalCapabilities, Error>
    }

    var loadLanesOverrideForTesting: (() async -> Lanes)?

    func load() async {
        guard let api else { return }
        generation &+= 1
        let current = generation
        isLoading = true
        errorMessage = nil
        let query = locationQuery
        let lanes: Lanes
        if let override = loadLanesOverrideForTesting {
            lanes = await override()
        } else {
            async let skillsFetch: SkillListResponse = api.get("api/skill", query: query)
            async let agentsFetch: AgentListResponse = api.get("api/agent", query: query)
            async let legacyAgentsFetch: [LegacyAgentInfo] = api.get("agent", query: query)
            async let mcpFetch: [String: MCPStatus] = api.get("mcp")
            async let capabilitiesFetch: ExperimentalCapabilities = api.get("experimental/capabilities")
            var skillsResult: Result<[SkillInfo], Error>
            var agentsResult: Result<[AgentInfo], Error>
            var mcpResult: Result<[String: MCPStatus], Error>
            var capabilitiesResult: Result<ExperimentalCapabilities, Error>
            do { skillsResult = .success(try await skillsFetch.data) }
            catch { skillsResult = .failure(error) }
            do {
                let primary = try await agentsFetch.data
                let legacy = (try? await legacyAgentsFetch) ?? []
                agentsResult = .success(Self.mergeAgents(primary, legacy))
            } catch {
                do {
                    agentsResult = .success(try await legacyAgentsFetch.map(\.agentInfo))
                } catch {
                    agentsResult = .failure(error)
                }
            }
            do { mcpResult = .success(try await mcpFetch) }
            catch { mcpResult = .failure(error) }
            do { capabilitiesResult = .success(try await capabilitiesFetch) }
            catch { capabilitiesResult = .failure(error) }
            lanes = Lanes(
                skills: skillsResult,
                agents: agentsResult,
                mcp: mcpResult,
                capabilities: capabilitiesResult
            )
        }
        // Lane-by-lane publication: one flaky or missing endpoint (e.g. an
        // older server without `experimental/capabilities`) must not throw
        // away the skills/agents that already succeeded — the whole page
        // would otherwise render empty on a partial failure.
        guard current == generation else { return }
        do { skills = try lanes.skills.get() }
        catch { errorMessage = UserFacingError.message(error) }
        do { agents = try lanes.agents.get() }
        catch { errorMessage = UserFacingError.message(error) }
        do { mcpStatus = try lanes.mcp.get() }
        catch { errorMessage = UserFacingError.message(error) }
        do { capabilities = try lanes.capabilities.get() }
        catch { errorMessage = UserFacingError.message(error) }
        if current == generation {
            isLoading = false
        }
    }

    /// `/api/agent` omits some built-in primary agents (goal/ask) even though
    /// `/agent` reports them. Keep the richer v2 entries and append visible
    /// primary agents the v2 list missed.
    static func mergeAgents(_ primary: [AgentInfo], _ legacy: [LegacyAgentInfo]) -> [AgentInfo] {
        var seen = Set(primary.map(\.id))
        var merged = primary
        for info in legacy {
            guard !seen.contains(info.name),
                  (info.hidden ?? false) == false,
                  (info.mode ?? "primary") == "primary" else { continue }
            seen.insert(info.name)
            merged.append(info.agentInfo)
        }
        return merged
    }

    func connectMCP(_ name: String) async {
        await mutateMCP(name) { api, query in
            _ = try await api.post("mcp/\(name)/connect", query: query, body: nil) as Bool
        }
    }

    func disconnectMCP(_ name: String) async {
        await mutateMCP(name) { api, query in
            _ = try await api.post("mcp/\(name)/disconnect", query: query, body: nil) as Bool
        }
    }

    private func mutateMCP(
        _ name: String,
        operation: (APIClient, [String: String]) async throws -> Void
    ) async {
        guard let api else { return }
        let directory = self.directory
        let workspace = self.workspace
        errorMessage = nil
        do {
            try await operation(api, locationQuery)
            // A concurrent MCP mutation's `load()` bumps `generation`; that
            // must not make a later mutation's success (or failure) disappear.
            // Only a server or project switch invalidates this response.
            guard api === self.api,
                  directory == self.directory,
                  workspace == self.workspace else { return }
            await load()
        } catch {
            guard api === self.api,
                  directory == self.directory,
                  workspace == self.workspace else { return }
            errorMessage = UserFacingError.message(error)
        }
    }
}

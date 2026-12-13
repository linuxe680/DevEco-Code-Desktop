import XCTest
@testable import DevEcoCodeDesktop

/// Covers the tenth audit round's store cleanups: URL/project switching must
/// not serve the previous server's published state, `ToolingStore.load` must
/// keep successful lanes when one endpoint fails, and the export timestamp
/// must adapt between seconds and milliseconds.
@MainActor
final class StoreCleanupFixTests: XCTestCase {

    private struct TestError: Error {}

    private var savedDefaults: [String: Any] = [:]

    override func setUp() {
        super.setUp()
        savedDefaults = UserDefaults.standard.dictionaryRepresentation()
    }

    override func tearDown() {
        for (key, value) in savedDefaults {
            UserDefaults.standard.set(value, forKey: key)
        }
        super.tearDown()
    }

    // MARK: - ToolingStore.load lane isolation

    private func makeSkill() throws -> SkillInfo {
        try JSONDecoder().decode(
            SkillInfo.self,
            from: Data(#"{"name":"demo","description":"d","location":"project","content":"c"}"#.utf8)
        )
    }

    private func makeAgent() throws -> AgentInfo {
        try JSONDecoder().decode(
            AgentInfo.self,
            from: Data(#"{"id":"a1","model":null,"description":null,"system":null,"mode":null,"hidden":false,"color":null,"steps":null}"#.utf8)
        )
    }

    /// One failing endpoint (an older server without
    /// `experimental/capabilities`) must not throw away the skills/agents
    /// that already succeeded — the whole page used to render empty.
    func testLoadKeepsSuccessfulLanesWhenCapabilitiesFail() async throws {
        let store = ToolingStore()
        let skill = try makeSkill()
        let agent = try makeAgent()
        store.loadLanesOverrideForTesting = {
            ToolingStore.Lanes(
                skills: .success([skill]),
                agents: .success([agent]),
                mcp: .success(["fs": .connected]),
                capabilities: .failure(TestError())
            )
        }
        store.connect(baseURL: URL(string: "http://127.0.0.1:1")!)
        await store.load()

        XCTAssertEqual(store.skills.map(\.id), [skill.id])
        XCTAssertEqual(store.agents.map(\.id), [agent.id])
        XCTAssertNotNil(store.mcpStatus["fs"])
        XCTAssertNotNil(store.errorMessage, "the failed lane is reported")
        XCTAssertFalse(store.isLoading)
    }

    /// A failed lane keeps the previous value instead of wiping it.
    func testLoadFailureKeepsPreviousLaneValue() async throws {
        let store = ToolingStore()
        let skill = try makeSkill()
        store.loadLanesOverrideForTesting = {
            ToolingStore.Lanes(
                skills: .success([skill]),
                agents: .success([]),
                mcp: .success([:]),
                capabilities: .success(ExperimentalCapabilities(backgroundSubagents: nil))
            )
        }
        store.connect(baseURL: URL(string: "http://127.0.0.1:1")!)
        await store.load()
        XCTAssertEqual(store.skills.map(\.id), [skill.id])

        store.loadLanesOverrideForTesting = {
            ToolingStore.Lanes(
                skills: .failure(TestError()),
                agents: .success([]),
                mcp: .success([:]),
                capabilities: .success(ExperimentalCapabilities(backgroundSubagents: nil))
            )
        }
        await store.load()

        XCTAssertEqual(
            store.skills.map(\.id), [skill.id],
            "a failed skills fetch must not wipe the previously loaded list"
        )
        XCTAssertNotNil(store.errorMessage)
    }

    /// `/api/agent` hides goal/ask; `/agent` still reports them as visible
    /// primary agents. The merge must add those two without duplicating
    /// build/plan or surfacing hidden/subagent entries.
    func testLegacyAgentMergeAddsGoalAndAsk() throws {
        let build = try JSONDecoder().decode(
            AgentInfo.self,
            from: Data(#"{"id":"build","mode":"primary","hidden":false,"system":"s"}"#.utf8)
        )
        let plan = try JSONDecoder().decode(
            AgentInfo.self,
            from: Data(#"{"id":"plan","mode":"primary","hidden":false,"system":"p"}"#.utf8)
        )
        let legacy = [
            LegacyAgentInfo(name: "build", description: "duplicate", mode: "primary", hidden: nil, color: nil),
            LegacyAgentInfo(name: "goal", description: "goal agent", mode: "primary", hidden: nil, color: "info"),
            LegacyAgentInfo(name: "ask", description: "ask agent", mode: "primary", hidden: nil, color: "#A89FF9"),
            LegacyAgentInfo(name: "debug", description: "hidden", mode: "primary", hidden: true, color: nil),
            LegacyAgentInfo(name: "general", description: "subagent", mode: "subagent", hidden: nil, color: nil),
        ]

        let merged = ToolingStore.mergeAgents([build, plan], legacy)

        XCTAssertEqual(merged.map(\.id), ["build", "plan", "goal", "ask"])
        XCTAssertEqual(merged.first(where: { $0.id == "build" })?.system, "s")
        XCTAssertEqual(merged.first(where: { $0.id == "goal" })?.description, "goal agent")
        XCTAssertEqual(merged.first(where: { $0.id == "ask" })?.color, "#A89FF9")
    }

    // MARK: - URL / project switch cleanup

    /// Switching servers must not serve the old server's providers while the
    /// new `load()` is in flight (P1-6).
    func testProviderConnectToNewURLClearsPreviousServerState() {
        let store = ProviderStore()
        store.providers = [ProviderEntry(id: "p1", name: "Old Server", npm: "@ai-sdk/openai-compatible",
                                         rawOptions: [:], rawModels: [:], models: [])]
        store.defaultModel = "old-model"
        store.catalog = []

        store.connect(baseURL: URL(string: "http://127.0.0.1:1111")!)
        // Same-URL reconnect keeps state; a different URL must wipe it.
        store.connect(baseURL: URL(string: "http://127.0.0.1:2222")!)

        XCTAssertTrue(store.providers.isEmpty, "stale providers must not survive a server switch")
        XCTAssertEqual(store.defaultModel, "")
    }

    /// Switching servers must not serve the old workspace's skills/agents.
    func testToolingConnectToNewURLClearsPreviousProjectState() async throws {
        let store = ToolingStore()
        let skill = try makeSkill()
        store.loadLanesOverrideForTesting = {
            ToolingStore.Lanes(
                skills: .success([skill]),
                agents: .success([]),
                mcp: .success([:]),
                capabilities: .success(ExperimentalCapabilities(backgroundSubagents: nil))
            )
        }
        store.connect(baseURL: URL(string: "http://127.0.0.1:1111")!)
        let deadline = Date().addingTimeInterval(5)
        while (store.isLoading || store.skills.isEmpty) && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(store.skills.map(\.id), [skill.id])

        store.connect(baseURL: URL(string: "http://127.0.0.1:2222")!)
        XCTAssertTrue(
            store.skills.isEmpty && store.agents.isEmpty,
            "the old workspace's skills must go before the new fetch lands"
        )
    }

    /// A project switch (same server) clears the old workspace's skills too.
    func testConfigureLocationChangeClearsPreviousProjectState() async throws {
        let store = ToolingStore()
        let skill = try makeSkill()
        store.loadLanesOverrideForTesting = {
            ToolingStore.Lanes(
                skills: .success([skill]),
                agents: .success([]),
                mcp: .success([:]),
                capabilities: .success(ExperimentalCapabilities(backgroundSubagents: nil))
            )
        }
        store.connect(baseURL: URL(string: "http://127.0.0.1:1")!)
        let deadline = Date().addingTimeInterval(5)
        while (store.isLoading || store.skills.isEmpty) && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(store.skills.map(\.id), [skill.id])

        store.configureLocation(directory: "/other/project", workspace: nil)
        XCTAssertTrue(
            store.skills.isEmpty && store.agents.isEmpty,
            "a project switch must not serve the previous workspace's skills"
        )
    }

    // MARK: - Export timestamp adaptation

    /// A seconds-granularity server must not export 1970 timestamps: the
    /// export path uses the same adaptive conversion as `serverDate`.
    func testExportTimestampAdaptsSecondsAndMilliseconds() {
        func info(created: Double) -> MessageInfo {
            MessageInfo(
                id: "m", role: "assistant", modelID: nil, providerID: nil,
                cost: nil, tokens: nil, time: MessageTime(created: created, completed: created + 1_000)
            )
        }
        let milliseconds = TranscriptExporter.metaSuffix(info(created: 1_700_000_000_000))
        let seconds = TranscriptExporter.metaSuffix(info(created: 1_700_000_000))
        XCTAssertFalse(milliseconds.isEmpty)
        XCTAssertEqual(
            milliseconds, seconds,
            "the same instant expressed in seconds vs milliseconds must render identically"
        )
    }

    // MARK: - ToolCardContext equality

    /// Pending questions compare by request id: a card must not observe the
    /// whole store, and equal snapshots must compare equal.
    func testToolCardContextComparesPendingQuestionIDs() throws {
        func request(_ id: String, session: String) throws -> UserQuestionRequest {
            try JSONDecoder().decode(
                UserQuestionRequest.self,
                from: Data(#"{"id":"\#(id)","sessionID":"\#(session)","questions":[]}"#.utf8)
            )
        }
        let a = ToolCardContext(isSending: false, pendingQuestions: [try request("q1", session: "s")], selectedSessionID: "s")
        let b = ToolCardContext(isSending: false, pendingQuestions: [try request("q1", session: "s")], selectedSessionID: "s")
        let different = ToolCardContext(isSending: false, pendingQuestions: [try request("q2", session: "s")], selectedSessionID: "s")
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, different)
    }
}

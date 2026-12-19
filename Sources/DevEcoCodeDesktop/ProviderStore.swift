import Foundation
import Combine

extension Notification.Name {
    /// 服务端 "Always allow" 规则变更后发出，SessionStore 据此刷新本地缓存。
    static let savedPermissionsDidChange = Notification.Name("savedPermissionsDidChange")
}

@MainActor
final class ProviderStore: ObservableObject {
    @Published var providers: [ProviderEntry] = [] {
        didSet {
            // Compare full entries, not just ids: renaming a provider model
            // keeps the id list identical, but the cached display names used
            // by message metadata would stay stale.
            if providers != oldValue { rebuildModelLookup() }
        }
    }
    @Published var catalog: [CatalogProvider] = []
    @Published var defaultModel = ""
    @Published var errorMessage: String?
    @Published var isSaving = false
    /// Every runnable model from GET /api/model (built-ins + configured).
    @Published private(set) var serverModels: [ServerModel] = [] {
        didSet { rebuildServerModelLookup() }
    }
    /// "providerID/modelID" → model, so `variants`/`contextLimit` (called for
    /// every composer render) stop scanning the model list.
    private var serverModelsByKey: [String: ServerModel] = [:]
    /// OAuth providers such as `deveco` are advertised by `GET /provider`
    /// after sign-in but are omitted from `GET /api/model`. Keep them in the
    /// model picker so a successful login immediately exposes built-in models.
    private var signedInCatalogModelChoices: [ModelChoice] = []
    /// Cached model list for pickers and hot-path lookups; rebuilt only when
    /// serverModels/providers change (was rebuilt+sorted on every access).
    @Published private(set) var allModelChoices: [ModelChoice] = []
    /// The ids of `allModelChoices`, built alongside it. `ContentView` seeds
    /// `SessionStore.availableModels` from this at launch and on every provider
    /// update; rebuilding the Set at those call sites was duplicate work.
    @Published private(set) var allModelIDs: Set<String> = []
    /// True only after config, provider catalog, and `/api/model` have all
    /// loaded successfully for the current connection. Model repair must wait
    /// for this flag: the three responses rebuild `allModelChoices` at
    /// different times, and repairing against an intermediate list silently
    /// resets a valid saved selection to the default after a restart.
    @Published private(set) var isModelCatalogReady = false
    /// O(1) display-name lookup for message metadata (rebuilt on load).
    private var modelChoicesByID: [String: ModelChoice] = [:]
    private var modelNameBySuffix: [String: String] = [:]
    /// Normalized catalog ids used when the server reports a slightly
    /// different id (vendor suffix differences).
    private var modelNameByLooseID: [(key: String, name: String)] = []
    /// Memoizes the substring fallback below; the model-id set is small but
    /// this lookup runs for every streamed message's metadata.
    /// Misses are cached too — a plain `[String: String?]` would drop the key
    /// when storing `nil` and rescan every model on each streamed message.
    private enum FuzzyNameLookup {
        case miss
        case hit(String)
    }
    private var fuzzyNameCache: [String: FuzzyNameLookup] = [:]
    /// In-flight `load()` calls are generation-tagged. A save/delete followed
    /// by `load()` must not be overwritten by an older fetch already running
    /// (load fetches config/catalog/models in parallel).
    private var loadGeneration = 0
    /// Bumped only when the server connection changes. Mutations use this so
    /// a concurrent refresh cannot make a successful PATCH look like a
    /// failure, while a response from the previous server is still dropped.
    private var connectionGeneration = 0
    /// Generation of the first load issued for this connection. Mutations
    /// invalidate only loads that started before the mutation; the refresh
    /// they issue themselves must be allowed to repaint the new server state.
    private var loadGenerationAtLastConnect = 0
    /// Identity of the in-flight `loadTask`. `load()` bumps `loadGeneration`
    /// itself, so the task cannot recognise itself by that counter.
    private var loadTaskID: UUID?

    private func rebuildModelLookup() {
        fuzzyNameCache.removeAll()
        var lookup: [String: ModelChoice] = [:]
        var seen = Set<String>()
        var choices: [ModelChoice] = []
        for model in serverModels {
            let providerID = model.providerID ?? "unknown"
            let id = "\(providerID)/\(model.id)"
            guard seen.insert(id).inserted else { continue }
            let choice = ModelChoice(
                id: id,
                provider: providerID,
                name: model.name ?? model.id,
                contextWindow: safeInt(model.limit?.context ?? 0),
                reasoning: !(model.variants ?? []).isEmpty
            )
            choices.append(choice)
            lookup[id] = choice
        }
        for provider in providers {
            for model in provider.models {
                let id = "\(provider.id)/\(model.id)"
                guard seen.insert(id).inserted else { continue }
                let choice = ModelChoice(
                    id: id,
                    provider: provider.id,
                    name: model.name,
                    contextWindow: model.context,
                    reasoning: model.reasoning
                )
                choices.append(choice)
                lookup[id] = choice
            }
        }
        for choice in signedInCatalogModelChoices where seen.insert(choice.id).inserted {
            choices.append(choice)
            lookup[choice.id] = choice
        }
        let sorted = choices.sorted { ($0.provider, $0.name) < ($1.provider, $1.name) }
        allModelChoices = sorted
        allModelIDs = Set(sorted.map(\.id))
        for choice in sorted {
            lookup[choice.id] = choice
        }
        modelChoicesByID = lookup
        var namesBySuffix: [String: String] = [:]
        var loose: [(key: String, name: String)] = []
        for choice in sorted {
            // choice.id 形如 "providerID/modelID"；按 modelID 建索引，
            // 不能用展示名，展示名常与 ID 不同。
            guard let slash = choice.id.firstIndex(of: "/") else { continue }
            let modelID = String(choice.id[choice.id.index(after: slash)...])
            if namesBySuffix[modelID] == nil { namesBySuffix[modelID] = choice.name }
            loose.append((normalizedModelKey(choice.id), choice.name))
        }
        modelNameByLooseID = loose
        modelNameBySuffix = namesBySuffix
    }

    /// Display name for a "providerID/modelID" identifier; falls back to a
    /// fuzzy match on the bare model id. Hot path during streaming.
    func modelDisplayName(for identifier: String, fuzzyModel: String) -> String? {
        if let choice = modelChoicesByID[identifier] { return choice.name }
        if let exact = modelNameBySuffix[fuzzyModel] { return exact }
        // Server-reported ids can carry a vendor suffix the catalog spells out
        // (`hy4flash` vs `hy4flash-free`). Accept a unique prefix match only,
        // so a base id never resolves to its `-max` sibling.
        if let loose = uniqueCatalogModelName(for: identifier, in: modelNameByLooseID) {
            return loose
        }
        if let cached = fuzzyNameCache[fuzzyModel] {
            switch cached {
            case .miss: return nil
            case .hit(let name): return name
            }
        }
        let match = modelChoicesByID.values
            .first { $0.name.localizedCaseInsensitiveContains(fuzzyModel) }?.name
        fuzzyNameCache[fuzzyModel] = match.map(FuzzyNameLookup.hit) ?? .miss
        return match
    }
    /// "Always allow" rules saved via permission cards; revocable.
    @Published private(set) var savedPermissions: [SavedPermission] = []

    private var api: APIClient?
    private var rawConfig: [String: JSONValue] = [:]
    /// True only after `/config` has been fetched successfully for the current
    /// connection. Mutations must not derive a full PATCH body from an empty or
    /// stale `rawConfig`, or they wipe the server's other providers.
    private var hasLoadedConfig = false
    private var loadTask: Task<Void, Never>?

    private func rebuildServerModelLookup() {
        // Model names can disappear or become duplicated; stale fuzzy hits
        // would keep returning a name for a deleted model.
        fuzzyNameCache.removeAll()
        var lookup: [String: ServerModel] = [:]
        lookup.reserveCapacity(serverModels.count)
        for model in serverModels {
            guard let provider = model.providerID else { continue }
            lookup["\(provider)/\(model.id)"] = model
        }
        serverModelsByKey = lookup
    }

    /// Variant ids (e.g. reasoning effort) available for the given model.
    func variants(for modelID: String?) -> [String] {
        guard let modelID else { return [] }
        return (serverModelsByKey[modelID]?.variants ?? []).map(\.id)
    }

    /// Context window (tokens) of the given "providerID/modelID" selection.
    func contextLimit(for modelID: String?) -> Double? {
        guard let modelID else { return nil }
        return serverModelsByKey[modelID]?.limit?.context
    }

    func loadSavedPermissions() async {
        guard let api else { return }
        let generation = connectionGeneration
        do {
            let response: SavedPermissionResponse = try await api.get("api/permission/saved")
            guard generation == connectionGeneration, api === self.api else { return }
            savedPermissions = response.data ?? []
            // 服务端是"Always allow"规则的唯一真相：用服务端列表覆盖客户端缓存，
            // 避免用户在设置页撤销后客户端仍按旧规则自动放行。
            if let rules = Self.permissionRules(from: savedPermissions) {
                AppSettings.applyServerSavedRules(rules)
                NotificationCenter.default.post(name: .savedPermissionsDidChange, object: nil)
            }
        } catch {
            guard generation == connectionGeneration, api === self.api else { return }
            errorMessage = UserFacingError.message(error)
        }
    }

    /// Maps `/api/permission/saved` to the `"tool|pattern"` keys this client
    /// answers permission requests with.
    ///
    /// Returns `nil` when the payload is a schema this build cannot read:
    /// records arrived but none of them named a tool. Overwriting in that case
    /// would erase every client-side "Always allow" rule the user just
    /// recorded, so the caller keeps the local set instead. An empty list is a
    /// genuine "nothing saved" and returns `[]`, which does overwrite.
    nonisolated static func permissionRules(from saved: [SavedPermission]) -> [String]? {
        SavedPermission.rules(from: saved)
    }

    /// Revokes an "Always allow" rule.
    func deleteSavedPermission(_ saved: SavedPermission) async {
        guard let api else { return }
        let generation = connectionGeneration
        do {
            try await api.delete("api/permission/saved/\(saved.id)")
            guard generation == connectionGeneration, api === self.api else { return }
            await loadSavedPermissions()
        } catch {
            guard generation == connectionGeneration, api === self.api else { return }
            errorMessage = UserFacingError.message(error)
        }
    }

    func connect(baseURL: URL) {
        if let api, api.baseURL == baseURL, loadTask != nil { return }
        // Switching servers must not serve the old server's state while the
        // new `load()` is in flight: generation guards only stop stale
        // *responses* from publishing, not state that is already published.
        // Mirror `disconnect()`'s wipe, but keep the fresh client.
        if let current = api, current.baseURL != baseURL {
            providers = []
            catalog = []
            rawConfig = [:]
            hasLoadedConfig = false
            signedInCatalogModelChoices = []
            savedPermissions = []
            serverModels = []
            defaultModel = ""
            errorMessage = nil
            isModelCatalogReady = false
            rebuildModelLookup()
        }
        api = APIClient(baseURL: baseURL)
        isModelCatalogReady = false
        connectionGeneration &+= 1
        loadGeneration &+= 1
        loadGenerationAtLastConnect = loadGeneration
        // `load()` bumps `loadGeneration` on entry, so the counter captured
        // here never matched again and `loadTask` was never cleared. Every
        // later connect() to the same URL then saw a non-nil task and returned
        // early, silently skipping the reconnect. Track the task by identity.
        let taskID = UUID()
        loadTaskID = taskID
        loadTask = Task { [weak self] in
            await self?.load()
            guard let self, self.loadTaskID == taskID else { return }
            self.loadTask = nil
            self.loadTaskID = nil
        }
    }

    func disconnect() {
        api = nil
        connectionGeneration &+= 1
        loadGeneration &+= 1
        loadGenerationAtLastConnect = loadGeneration
        loadTask?.cancel()
        loadTask = nil
        loadTaskID = nil
        providers = []
        catalog = []
        rawConfig = [:]
        hasLoadedConfig = false
        signedInCatalogModelChoices = []
        savedPermissions = []
        errorMessage = nil
        serverModels = []
        defaultModel = ""
        isModelCatalogReady = false
        rebuildModelLookup()
    }

    func load() async {
        guard let api else { return }
        loadGeneration &+= 1
        let generation = loadGeneration
        isModelCatalogReady = false
        var configLoaded = false
        var catalogLoaded = false
        var modelsLoaded = false
        async let configFetch: JSONValue = api.get("config")
        async let catalogFetch: CatalogResponse = api.get("provider")
        async let modelsFetch: ModelListResponse = api.get("api/model")
        do {
            let config = try await configFetch
            guard generation == loadGeneration, api === self.api else { return }
            rawConfig = config.objectValue ?? [:]
            hasLoadedConfig = true
            defaultModel = rawConfig["model"]?.stringValue ?? ""
            let providerObjects = rawConfig["provider"]?.objectValue ?? [:]
            providers = providerObjects.compactMap { ProviderEntry.parse(id: $0.key, value: $0.value) }
                .sorted { $0.id < $1.id }
            configLoaded = true
        } catch {
            guard generation == loadGeneration, api === self.api else { return }
            errorMessage = UserFacingError.message(error)
        }
        do {
            let response = try await catalogFetch
            guard generation == loadGeneration, api === self.api else { return }
            catalog = response.all.sorted { $0.displayName < $1.displayName }
            signedInCatalogModelChoices = devecoCatalogModelChoices()
            rebuildModelLookup()
            catalogLoaded = true
        } catch {
            guard generation == loadGeneration, api === self.api else { return }
            errorMessage = UserFacingError.message(error)
        }
        do {
            let models = try await modelsFetch.data ?? []
            guard generation == loadGeneration, api === self.api else { return }
            serverModels = models
            modelsLoaded = true
        } catch {
            // Model list is decoration for the picker; keep quiet on failure.
        }
        guard generation == loadGeneration, api === self.api else { return }
        rebuildModelLookup()
        isModelCatalogReady = configLoaded && catalogLoaded && modelsLoaded
    }

    /// Testable seam: Huawei models are advertised by `/provider` before a
    /// sign-in, so they must only enter the model picker with a credential.
    nonisolated static func devecoCatalogModelChoices(
        catalog: [CatalogProvider],
        hasCredential: Bool
    ) -> [ModelChoice] {
        guard hasCredential else { return [] }
        return catalog.filter { $0.id == "deveco" }.flatMap { $0.modelChoices() }
    }

    private func devecoCatalogModelChoices() -> [ModelChoice] {
        Self.devecoCatalogModelChoices(
            catalog: catalog,
            hasCredential: ProviderAuthService.hasDevecoCredential()
        )
    }

    /// Rebuilds the OAuth model choices after a credential was restored from
    /// the legacy location. Without this the picker stayed empty until the
    /// user left and re-opened Settings.
    func refreshCredentialCatalogIfNeeded() async {
        guard api != nil else { return }
        signedInCatalogModelChoices = devecoCatalogModelChoices()
        rebuildModelLookup()
    }

    /// Test seam for the credential-recovery catalog refresh.
    func refreshCredentialCatalogForTesting(hasCredential: Bool) {
        signedInCatalogModelChoices = Self.devecoCatalogModelChoices(
            catalog: catalog,
            hasCredential: hasCredential
        )
        rebuildModelLookup()
    }

    /// Whether a load that began before the latest mutation is still allowed
    /// to publish. Used by tests to pin stale-refresh behavior.
    func isStaleLoadForTesting(_ generation: Int) -> Bool {
        generation < loadGenerationAtLastConnect || generation < loadGeneration
    }

    func providerFromCatalog(_ item: CatalogProvider) -> ProviderEntry? {
        let object: [String: JSONValue] = [
            "name": .string(item.displayName),
            "npm": .string("@ai-sdk/openai-compatible"),
            "options": .object([:]),
            "models": .object(item.models ?? [:]),
        ]
        return ProviderEntry.parse(id: item.id, value: .object(object))
    }

    /// Makes sure `rawConfig` reflects the current server before a mutation
    /// builds a full replacement `provider` object from it. Waits for an
    /// in-flight first load instead of cancelling it and patching an empty map.
    private func ensureConfigLoaded(generation: Int) async -> Bool {
        if !hasLoadedConfig {
            if let task = loadTask {
                await task.value
            } else {
                await load()
            }
        }
        guard generation == connectionGeneration, api === self.api else { return false }
        guard hasLoadedConfig else {
            if errorMessage == nil {
                errorMessage = NSLocalizedString(
                    "Server configuration is not loaded yet. Try again once the connection is ready.",
                    comment: ""
                )
            }
            return false
        }
        return true
    }

    func save(_ provider: ProviderEntry) async -> Bool {
        guard let api else { return false }
        guard !isSaving else { return false }
        isSaving = true
        defer { isSaving = false }
        let generation = connectionGeneration
        guard await ensureConfigLoaded(generation: generation) else { return false }
        // A load already in flight read the pre-save config. Invalidate it so
        // it cannot repaint stale providers after the PATCH succeeds.
        loadGeneration &+= 1
        var providerObjects = rawConfig["provider"]?.objectValue ?? [:]
        providerObjects[provider.id] = provider.jsonValue()
        do {
            let body = ["provider": JSONValue.object(providerObjects)]
            let _: JSONValue = try await api.patch("config", body: body.jsonData())
            guard generation == connectionGeneration, api === self.api else { return false }
            await load()
            return true
        } catch {
            guard generation == connectionGeneration, api === self.api else { return false }
            errorMessage = UserFacingError.message(error)
            return false
        }
    }

    /// Picks a still-runnable default when the provider holding the current
    /// default is removed. `nil` means the default is unaffected; `""` means
    /// clear it. Testable without a live server.
    nonisolated static func replacementDefaultModel(
        current: String,
        deletedProviderID: String,
        availableModels: [ServerModel],
        clientDefault: String = AppSettings.defaultSessionModel
    ) -> String? {
        // The client-side default is independent of the server's configured
        // model. Deleting a provider must not silently repoint new sessions
        // to a model the user never chose for this app; use a runnable server
        // model instead and let the Settings picker stay untouched.
        return replacementDefaultModel(
            current: current,
            deletedProviderID: deletedProviderID,
            availableModels: availableModels,
            fallbackClientDefault: nil
        )
    }

    /// Uses the already-built provider/model catalog as a fallback when the
    /// `/api/model` list has not loaded yet. Without this, deleting the
    /// provider that owns the default model sent `model: ""` even though
    /// other configured providers were still available.
    nonisolated static func replacementDefaultModel(
        current: String,
        deletedProviderID: String,
        availableModelIDs: [String]
    ) -> String? {
        guard !deletedProviderID.isEmpty,
              current.hasPrefix(deletedProviderID + "/") else { return nil }
        return availableModelIDs.first {
            !$0.isEmpty && !$0.hasPrefix(deletedProviderID + "/")
        } ?? ""
    }

    nonisolated private static func replacementDefaultModel(
        current: String,
        deletedProviderID: String,
        availableModels: [ServerModel],
        fallbackClientDefault: String?
    ) -> String? {
        guard !deletedProviderID.isEmpty,
              current.hasPrefix(deletedProviderID + "/") else { return nil }
        let candidates = (fallbackClientDefault.map { [$0] } ?? []) + availableModels.compactMap { model -> String? in
            guard let providerID = model.providerID else { return nil }
            return "\(providerID)/\(model.id)"
        }
        return candidates.first {
            !$0.isEmpty && !$0.hasPrefix(deletedProviderID + "/")
        } ?? ""
    }

    func delete(_ provider: ProviderEntry) async {
        guard let api else { return }
        guard !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        let generation = connectionGeneration
        guard await ensureConfigLoaded(generation: generation) else { return }
        loadGeneration &+= 1
        var providerObjects = rawConfig["provider"]?.objectValue ?? [:]
        providerObjects.removeValue(forKey: provider.id)
        var body: [String: JSONValue] = ["provider": JSONValue.object(providerObjects)]
        let previousDefault = defaultModel
        if let replacement = Self.replacementDefaultModel(
            current: previousDefault,
            deletedProviderID: provider.id,
            availableModelIDs: allModelChoices.map(\.id)
        ) {
            // Send the model change in the SAME patch. Clearing only the local
            // value used to be undone by load(), which read the stale server
            // config back and re-selected a model from the deleted provider.
            body["model"] = .string(replacement)
            defaultModel = replacement
        }
        do {
            let _: JSONValue = try await api.patch("config", body: JSONValue.object(body).jsonData())
            guard generation == connectionGeneration, api === self.api else { return }
            await load()
        } catch {
            guard generation == connectionGeneration, api === self.api else { return }
            defaultModel = previousDefault
            errorMessage = UserFacingError.message(error)
        }
    }

    func setDefaultModel(_ model: String) async {
        guard let api else { return }
        guard !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        let generation = connectionGeneration
        loadGeneration &+= 1
        do {
            let body = ["model": JSONValue.string(model)]
            let _: JSONValue = try await api.patch("config", body: body.jsonData())
            guard generation == connectionGeneration, api === self.api else { return }
            defaultModel = model
            await load()
        } catch {
            guard generation == connectionGeneration, api === self.api else { return }
            errorMessage = UserFacingError.message(error)
        }
    }
}

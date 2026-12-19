import XCTest
@testable import DevEcoCodeDesktop

/// Covers the seventeenth audit round: reconnect model selection, duplicate
/// session creation rows, and stale diff/VCS responses.
@MainActor
final class AuditRound17Tests: XCTestCase {
    private func diff(_ file: String) -> FileDiff {
        FileDiff(file: file, patch: nil, additions: nil, deletions: nil, status: nil)
    }

    private func status(_ file: String) throws -> VcsStatus {
        try JSONDecoder().decode(
            VcsStatus.self,
            from: Data(#"{"file":"\#(file)"}"#.utf8)
        )
    }

    private func vcsDiff(_ file: String) -> VcsDiff {
        VcsDiff(file: file, patch: nil, additions: nil, deletions: nil, status: nil)
    }

    func testMessageActionsCoordinatorTracksOnlyOneHoveredMessage() async {
        let coordinator = MessageActionsCoordinator()
        coordinator.setTranscriptHover(true)
        coordinator.setHover(true, for: "a")
        coordinator.setHover(true, for: "b")
        XCTAssertEqual(coordinator.hoveredMessageID, "b")

        coordinator.setHover(false, for: "a")
        try? await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertEqual(coordinator.hoveredMessageID, "b", "a late leave must not clear a newer row")

        coordinator.setHover(false, for: "b")
        coordinator.setTranscriptHover(false)
        try? await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertNil(coordinator.hoveredMessageID)
    }

    func testMessageActionsCoordinatorKeepsSelectionInsideTranscript() async {
        let coordinator = MessageActionsCoordinator()
        coordinator.setTranscriptHover(true)
        coordinator.setHover(true, for: "a")
        coordinator.setHover(false, for: "a")
        try? await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertEqual(
            coordinator.hoveredMessageID,
            "a",
            "moving between a message and its action strip must not clear the row"
        )

        coordinator.setTranscriptHover(false)
        try? await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertNil(coordinator.hoveredMessageID, "leaving the transcript clears the remaining row")
    }

    func testMessageActionsCoordinatorClearCancelsPendingHide() async {
        let coordinator = MessageActionsCoordinator()
        coordinator.setTranscriptHover(true)
        coordinator.setHover(true, for: "a")
        coordinator.setHover(false, for: "a")
        coordinator.clear()
        try? await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertNil(coordinator.hoveredMessageID)

        coordinator.setHover(true, for: "b")
        try? await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertEqual(coordinator.hoveredMessageID, "b")
    }

    func testExplicitServerDefaultSurvivesConnectFallback() {
        let previousDefault = AppSettings.defaultSessionModel
        let previousModels = AppSettings.sessionModels
        defer {
            AppSettings.defaultSessionModel = previousDefault
            AppSettings.sessionModels = previousModels
        }
        AppSettings.defaultSessionModel = "prov/global"
        AppSettings.sessionModels = ["s1": ""]

        let store = SessionStore()
        store.sessions = [
            Session(id: "s1", title: "one", directory: nil, time: nil, revert: nil),
        ]
        store.select("s1")
        XCTAssertNil(store.selectedModel)

        store.applyDefaultModelOnConnectIfNeeded()

        XCTAssertNil(
            store.selectedModel,
            "a reconnect must not replace an explicit Server default with the app-wide default"
        )
    }

    func testOlderDiffResponseDoesNotOverwriteNewerLoad() async {
        let store = SessionStore()
        store.api = APIClient(baseURL: URL(string: "http://127.0.0.1:1")!)
        store.selectedSessionID = "s1"

        var releaseFirst: CheckedContinuation<Void, Never>?
        var calls = 0
        store.diffStore.loadDiffOverrideForTesting = {
            calls += 1
            if calls == 1 {
                await withCheckedContinuation { continuation in
                    releaseFirst = continuation
                }
                return [self.diff("old.swift")]
            }
            return [self.diff("new.swift")]
        }

        let first = Task { await store.diffStore.loadDiff() }
        while releaseFirst == nil {
            await Task.yield()
        }
        await store.diffStore.loadDiff()
        XCTAssertEqual(store.diffs.map(\.file), ["new.swift"])

        releaseFirst?.resume()
        releaseFirst = nil
        await first.value
        XCTAssertEqual(
            store.diffs.map(\.file),
            ["new.swift"],
            "an older diff response must not replace a newer one"
        )
    }

    func testOlderVCSResponseDoesNotOverwriteNewerLoad() async throws {
        let store = SessionStore()
        store.api = APIClient(baseURL: URL(string: "http://127.0.0.1:1")!)
        store.fallbackDirectory = "/tmp/project"

        var releaseFirst: CheckedContinuation<Void, Never>?
        var calls = 0
        store.diffStore.loadVCSOverrideForTesting = {
            calls += 1
            if calls == 1 {
                await withCheckedContinuation { continuation in
                    releaseFirst = continuation
                }
                return ([try self.status("old.swift")], [self.vcsDiff("old.swift")])
            }
            return ([try self.status("new.swift")], [self.vcsDiff("new.swift")])
        }

        let first = Task { await store.diffStore.loadVCS() }
        while releaseFirst == nil {
            await Task.yield()
        }
        await store.diffStore.loadVCS()
        XCTAssertEqual(store.vcsStatus.map(\.file), ["new.swift"])
        XCTAssertEqual(store.vcsDiffs.map(\.file), ["new.swift"])

        releaseFirst?.resume()
        releaseFirst = nil
        await first.value
        XCTAssertEqual(
            store.vcsStatus.map(\.file),
            ["new.swift"],
            "an older VCS response must not replace a newer one"
        )
        XCTAssertEqual(store.vcsDiffs.map(\.file), ["new.swift"])
    }

    func testOlderUsageResponseDoesNotOverwriteNewerLoad() async {
        let store = UsageStore()
        let api = APIClient(baseURL: URL(string: "http://127.0.0.1:1")!)
        var releaseFirst: CheckedContinuation<Void, Never>?
        var calls = 0
        store.loadOverrideForTesting = {
            calls += 1
            if calls == 1 {
                await withCheckedContinuation { continuation in
                    releaseFirst = continuation
                }
                return UsageSummary(
                    total: UsageSummary.Total(sessions: 1, messages: 1, cost: 1),
                    models: []
                )
            }
            return UsageSummary(
                total: UsageSummary.Total(sessions: 2, messages: 2, cost: 2),
                models: []
            )
        }

        let first = Task { await store.load(api: api, isCurrent: { true }) }
        while releaseFirst == nil {
            await Task.yield()
        }
        await store.load(api: api, isCurrent: { true })
        XCTAssertEqual(store.summary?.total?.sessions, 2)

        releaseFirst?.resume()
        releaseFirst = nil
        await first.value
        XCTAssertEqual(
            store.summary?.total?.sessions,
            2,
            "an older usage response must not replace a newer one"
        )
    }

    func testStaleSSEDataAfterDisconnectIsIgnored() {
        let stream = EventStream()
        stream.decodeSynchronouslyForTesting = true
        var events: [DevEvent] = []
        stream.onEvent = { events.append($0) }

        stream.connect(baseURL: URL(string: "http://127.0.0.1:1")!)
        let staleTask = URLSession.shared.dataTask(
            with: URL(string: "http://127.0.0.1:1/event")!
        )
        stream.disconnect()

        stream.urlSession(
            URLSession.shared,
            dataTask: staleTask,
            didReceive: Data((#"data: {"type":"session.idle"}"# + "\n\n").utf8)
        )

        XCTAssertTrue(
            events.isEmpty,
            "a cancelled connection's late data callback must not reach the new stream"
        )
    }

    func testProviderDeletionUsesCatalogWhenServerModelsAreEmpty() {
        XCTAssertEqual(
            ProviderStore.replacementDefaultModel(
                current: "p1/old",
                deletedProviderID: "p1",
                availableModelIDs: ["p1/old", "p2/live"]
            ),
            "p2/live"
        )
        XCTAssertNil(
            ProviderStore.replacementDefaultModel(
                current: "p2/live",
                deletedProviderID: "p1",
                availableModelIDs: ["p2/live"]
            )
        )
    }

    func testCredentialCatalogRefreshPublishesOAuthModels() throws {
        let catalogJSON = Data(#"{"all":[{"id":"deveco","name":"DevEco","models":{"m1":{"name":"Model 1"}}}]}"#.utf8)
        let response = try JSONDecoder().decode(CatalogResponse.self, from: catalogJSON)
        let store = ProviderStore()
        store.catalog = response.all
        XCTAssertFalse(store.allModelIDs.contains("deveco/m1"))

        store.refreshCredentialCatalogForTesting(hasCredential: true)

        XCTAssertTrue(
            store.allModelIDs.contains("deveco/m1"),
            "a recovered credential must immediately expose its catalog models"
        )
    }

    func testQuestionDraftMutationDoesNotRepaintWholeSession() {
        let store = SessionStore()
        let draft = store.questionDraft(for: "q1")
        var storePublishes = 0
        var draftPublishes = 0
        let storeCancellable = store.objectWillChange.sink { _ in storePublishes += 1 }
        let draftCancellable = draft.objectWillChange.sink { _ in draftPublishes += 1 }

        store.updateQuestionDraft(for: "q1") { draft in
            draft.selections[0] = ["A", "B"]
        }

        XCTAssertEqual(draft.selections[0] ?? [], ["A", "B"])
        XCTAssertEqual(draftPublishes, 1)
        XCTAssertEqual(storePublishes, 0)
        withExtendedLifetime((storeCancellable, draftCancellable)) {}
    }
}

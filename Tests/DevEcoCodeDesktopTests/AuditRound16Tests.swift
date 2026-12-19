import XCTest
@testable import DevEcoCodeDesktop

/// Covers the sixteenth audit round: model-pick persistence across session
/// switches, snapshot/stream reconciliation, server-switch card cleanup, and
/// atomic credential replacement.
@MainActor
final class AuditRound16Tests: XCTestCase {
    private func event(_ json: String) throws -> DevEvent {
        try JSONDecoder.deveco.decode(DevEvent.self, from: Data(json.utf8))
    }

    func testExplicitServerDefaultSurvivesSessionSwitch() {
        let previousModels = AppSettings.sessionModels
        let previousVariants = AppSettings.sessionVariants
        let previousAgents = AppSettings.sessionAgents
        let previousDefault = AppSettings.defaultSessionModel
        defer {
            AppSettings.sessionModels = previousModels
            AppSettings.sessionVariants = previousVariants
            AppSettings.sessionAgents = previousAgents
            AppSettings.defaultSessionModel = previousDefault
        }
        AppSettings.sessionModels = [:]
        AppSettings.sessionVariants = [:]
        AppSettings.sessionAgents = [:]
        AppSettings.defaultSessionModel = "prov/global"

        let store = SessionStore()
        store.sessions = [
            Session(id: "s1", title: "one", directory: nil, time: nil, revert: nil),
            Session(id: "s2", title: "two", directory: nil, time: nil, revert: nil),
        ]
        store.select("s1")
        XCTAssertEqual(store.selectedModel, "prov/global")

        store.selectedModel = nil
        XCTAssertEqual(AppSettings.sessionModels["s1"], "")

        store.select("s2")
        XCTAssertNil(
            AppSettings.sessionModels["s2"],
            "a computed global default must not become an explicit session pick"
        )
        XCTAssertNil(
            AppSettings.sessionVariants["s2"],
            "programmatic variant restoration must not persist an empty entry"
        )
        XCTAssertNil(
            AppSettings.sessionAgents["s2"],
            "programmatic agent restoration must not persist an empty entry"
        )

        store.select("s1")
        XCTAssertNil(
            store.selectedModel,
            "an explicit Server default must keep overriding the app-wide default"
        )
    }

    func testProgrammaticServerModelIsNotFrozenWhenSwitchingAway() {
        let previousModels = AppSettings.sessionModels
        let previousDefault = AppSettings.defaultSessionModel
        defer {
            AppSettings.sessionModels = previousModels
            AppSettings.defaultSessionModel = previousDefault
        }
        AppSettings.sessionModels = [:]
        AppSettings.defaultSessionModel = ""

        let store = SessionStore()
        store.sessions = [
            Session(id: "s1", title: "one", directory: nil, time: nil, revert: nil),
            Session(id: "s2", title: "two", directory: nil, time: nil, revert: nil),
        ]
        store.selectedSessionID = "s1"
        store.applyServerModelIfUnpicked("prov/server", for: "s1")
        XCTAssertEqual(store.selectedModel, "prov/server")

        store.select("s2")
        XCTAssertNil(
            AppSettings.sessionModels["s1"],
            "the server-remembered model must remain a fallback after switching away"
        )
    }

    func testSnapshotKeepsDeltaBufferedAfterSnapshotRead() throws {
        let store = SessionStore()
        store.selectedSessionID = "s_stream"
        store.markActiveForTesting("s_stream")
        store.messages = [
            MessageRecord(
                info: MessageInfo(id: "m1", role: "assistant"),
                parts: [Part(id: "p1", type: "text", text: "Hello")]
            )
        ]
        // First delta flushes immediately and moves `lastDeltaFlush` to now.
        store.handle(try event(
            #"{"type":"message.part.delta","properties":{"sessionID":"s_stream","messageID":"m1","partID":"p1","field":"text","delta":" warm"}}"#
        ))
        store.messages = [
            MessageRecord(
                info: MessageInfo(id: "m1", role: "assistant"),
                parts: [Part(id: "p1", type: "text", text: "Hello")]
            )
        ]
        // This one stays buffered because it arrives inside the 30ms batch.
        store.handle(try event(
            #"{"type":"message.part.delta","properties":{"sessionID":"s_stream","messageID":"m1","partID":"p1","field":"text","delta":" world"}}"#
        ))
        XCTAssertEqual(
            store.pendingDeltaBytesForTesting(partID: "p1", messageID: "m1"),
            6
        )

        store.applyMessageSnapshotForTesting(
            [
                MessageRecord(
                    info: MessageInfo(id: "m1", role: "assistant"),
                    parts: [Part(id: "p1", type: "text", text: "Hello")]
                )
            ],
            sessionID: "s_stream"
        )

        XCTAssertEqual(store.messages[0].parts[0].text, "Hello world")
        XCTAssertEqual(
            store.pendingDeltaBytesForTesting(partID: "p1", messageID: "m1"),
            0
        )
    }

    func testSnapshotDoesNotRegressAlreadyFlushedStreamingText() {
        let store = SessionStore()
        store.selectedSessionID = "s_stream"
        store.markActiveForTesting("s_stream")
        store.messages = [
            MessageRecord(
                info: MessageInfo(id: "m1", role: "assistant"),
                parts: [Part(id: "p1", type: "text", text: "Hello world")]
            )
        ]

        store.applyMessageSnapshotForTesting(
            [
                MessageRecord(
                    info: MessageInfo(id: "m1", role: "assistant"),
                    parts: [Part(id: "p1", type: "text", text: "Hello")]
                )
            ],
            sessionID: "s_stream"
        )

        XCTAssertEqual(store.messages[0].parts[0].text, "Hello world")
    }

    func testSnapshotReconciliationPreservesMissingLocalPartTail() {
        XCTAssertEqual(
            SessionStore.reconcileSnapshotText(
                snapshot: "Hello",
                local: "",
                pending: " world"
            ),
            "Hello world"
        )
        XCTAssertEqual(
            SessionStore.reconcileSnapshotText(
                snapshot: "Hello world",
                local: "",
                pending: " world"
            ),
            "Hello world"
        )
        XCTAssertEqual(
            SessionStore.reconcileSnapshotText(
                snapshot: "Hello wor",
                local: "",
                pending: " world"
            ),
            "Hello world"
        )
    }

    func testSwitchingServersClearsPendingCards() throws {
        let store = SessionStore()
        store.connect(baseURL: URL(string: "http://127.0.0.1:4096")!)
        store.handle(try event(
            #"{"type":"permission.asked","properties":{"id":"perm1","sessionID":"s1","permission":"bash","patterns":["ls"]}}"#
        ))
        store.handle(try event(
            #"{"type":"question.asked","properties":{"id":"q1","sessionID":"s1","questions":[{"question":"Continue?","header":"Q","options":[{"label":"Yes"}]}]}}"#
        ))
        XCTAssertEqual(store.pendingPermissions.map(\.id), ["perm1"])
        XCTAssertEqual(store.pendingQuestions.map(\.id), ["q1"])

        store.connect(baseURL: URL(string: "http://127.0.0.1:4097")!)

        XCTAssertTrue(store.pendingPermissions.isEmpty)
        XCTAssertTrue(store.pendingQuestions.isEmpty)
    }

    func testCredentialCopyDoesNotDestroyDirectoryAtTarget() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("deveco-auth-dir-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("legacy/auth.json")
        let target = root.appendingPathComponent("server/deveco/auth.json")
        try FileManager.default.createDirectory(
            at: source.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("[{\"id\":\"deveco\",\"access\":\"token\"}]".utf8).write(to: source)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let sentinel = target.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: sentinel)

        XCTAssertFalse(
            ProviderAuthService.copyCredentialIfNeeded(from: source, to: target)
        )
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        XCTAssertEqual(try String(contentsOf: sentinel, encoding: .utf8), "keep")
    }
}

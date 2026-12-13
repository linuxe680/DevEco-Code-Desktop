import XCTest
@testable import DevEcoCodeDesktop

/// Covers the thirteenth audit round: async SSE decoding and the per-session
/// compaction marker when a row disappears from the server list.
@MainActor
final class AuditRound13Tests: XCTestCase {

    private let cacheKeys = ["cachedSessions", "cachedSelectedSession"]
    private var savedCache: [String: Any] = [:]

    override func setUp() {
        super.setUp()
        savedCache = [:]
        for key in cacheKeys {
            if let value = UserDefaults.standard.object(forKey: key) {
                savedCache[key] = value
            }
        }
    }

    override func tearDown() {
        for key in cacheKeys {
            if let value = savedCache[key] {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        super.tearDown()
    }

    private func event(_ json: String) throws -> DevEvent {
        try JSONDecoder.deveco.decode(DevEvent.self, from: Data(json.utf8))
    }

    func testVanishedSelectedSessionClearsCompactingState() {
        let store = SessionStore()
        store.sessions = [
            Session(id: "s1", title: "one", directory: nil, time: nil, revert: nil)
        ]
        store.selectedSessionID = "s1"
        store.setCompactingForTesting(true, for: "s1")
        XCTAssertTrue(store.isCompacting)

        store.forgetVanishedSessionForTesting("s1")

        XCTAssertFalse(store.isCompacting(for: "s1"))
        XCTAssertFalse(store.isCompacting)
    }

    func testVanishedBackgroundSessionClearsOnlyItsCompactingMarker() {
        let store = SessionStore()
        store.sessions = [
            Session(id: "s1", title: "one", directory: nil, time: nil, revert: nil),
            Session(id: "s2", title: "two", directory: nil, time: nil, revert: nil)
        ]
        store.selectedSessionID = "s1"
        store.setCompactingForTesting(true, for: "s1")
        store.setCompactingForTesting(true, for: "s2")

        store.forgetVanishedSessionForTesting("s2")

        XCTAssertTrue(store.isCompacting(for: "s1"))
        XCTAssertFalse(store.isCompacting(for: "s2"))
        XCTAssertTrue(store.isCompacting)
    }

    private func populateRuntimeState(for id: String, in store: SessionStore) throws {
        store.setCompactingForTesting(true, for: id)
        store.seedAutoRetryForTesting(id)
        store.setRetryBadgeForTesting(id)
        store.setLastSentPromptForTesting(
            PromptSnapshot(text: "hi", model: nil, variant: nil, agent: nil, attachments: []),
            for: id
        )
        store.markAbortRequestPendingForTesting(id)
        store.handle(try event(
            #"{"type":"session.status","properties":{"sessionID":"\#(id)","status":{"type":"busy"}}}"#
        ))
        store.handle(try event(
            #"{"type":"message.part.delta","properties":{"sessionID":"\#(id)","messageID":"m1","partID":"p1","delta":"x"}}"#
        ))
    }

    /// Deleting a row must not leave any runtime key behind. The seam
    /// enumerates every collection `purgeRuntimeState` owns, so adding a new
    /// dictionary without wiring it into the purge fails this test.
    func testDeletionLeavesNoPerSessionRuntimeKeys() throws {
        let store = SessionStore()
        store.sessions = [
            Session(id: "s1", title: "one", directory: nil, time: nil, revert: nil)
        ]
        store.selectedSessionID = "s1"
        try populateRuntimeState(for: "s1", in: store)
        XCTAssertTrue(
            store.perSessionRuntimeKeysForTesting().values.contains { $0.contains("s1") },
            "the fixture should actually populate runtime state"
        )

        store.markSessionDeletedForTesting("s1")

        for (name, keys) in store.perSessionRuntimeKeysForTesting() {
            XCTAssertFalse(keys.contains("s1"), "\(name) still holds the deleted session")
        }
        XCTAssertFalse(store.sessions.contains { $0.id == "s1" })
    }

    /// A vanished row keeps drafts/caches (it may come back) but none of its
    /// timers, badges or abort bookkeeping may survive.
    func testVanishedSessionLeavesNoPerSessionRuntimeKeys() throws {
        let store = SessionStore()
        store.sessions = [
            Session(id: "s1", title: "one", directory: nil, time: nil, revert: nil)
        ]
        store.selectedSessionID = "s1"
        try populateRuntimeState(for: "s1", in: store)

        store.forgetVanishedSessionForTesting("s1")

        for (name, keys) in store.perSessionRuntimeKeysForTesting() {
            XCTAssertFalse(keys.contains("s1"), "\(name) still holds the vanished session")
        }
        XCTAssertEqual(store.selectedSessionID, "s1", "the draft selection is kept")
        XCTAssertTrue(store.isSelectedSessionVanished)
    }

    /// The 200-byte cap can land exactly after a ".md" that was not the end of
    /// the original title. Appending the extension must not produce
    /// "name.md.md".
    func testFilenameTruncationDoesNotCreateDoubleExtension() {
        let prefix = String(repeating: "a", count: 197)
        let name = TranscriptExporter.sanitizedFilename(
            prefix + ".md" + String(repeating: "b", count: 50)
        )
        XCTAssertEqual(name, prefix + ".md")
        XCTAssertFalse(name.hasSuffix(".md.md"))
    }
}

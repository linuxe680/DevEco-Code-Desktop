import XCTest
@testable import DevEcoCodeDesktop

/// Covers the tenth audit round: the retry-badge wipe in
/// `clearStaleServerState`, and the guarantee that `finishRun` never
/// resurrects a per-session abort-generation key that cleanup already
/// removed (delete/vanish racing an in-flight abort).
@MainActor
final class AuditRound10Tests: XCTestCase {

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

    // MARK: - Retry badge lifecycle

    /// A retry badge belongs to one server process. A manual stream retry
    /// (`clearStaleServerState`) used to leave stale "Network error —
    /// retrying…" badges forever, because the only code that removed them
    /// (the cancelled auto-retry tasks) had just been cancelled.
    func testClearStaleServerStateDropsRetryBadges() {
        let store = SessionStore()
        store.setRetryBadgeForTesting("s_badge")
        XCTAssertTrue(store.isRetryBadgeTrackedForTesting("s_badge"))

        store.clearStaleServerStateForTesting()

        XCTAssertFalse(
            store.isRetryBadgeTrackedForTesting("s_badge"),
            "a server restart must not leave a retry badge for the old process"
        )
    }

    // MARK: - finishRun must not resurrect cleared keys

    /// Deleting a session mid-abort clears `abortGenerationBySession`; the
    /// abort POST's continuation then calls `finishRun`, whose old
    /// `default: 0` bump recreated the key — a leak nothing clears. After
    /// the fix the key must stay gone.
    func testFinishRunAfterDeleteDoesNotResurrectAbortGeneration() {
        let store = SessionStore()
        store.sessions = [Session(id: "s_del", title: "del", directory: nil, time: nil, revert: nil)]
        store.finishRunForTesting("s_del") // seeds the key (session exists)
        XCTAssertTrue(store.isAbortGenerationTrackedForTesting("s_del"))

        store.markSessionDeletedForTesting("s_del") // cleanup removes the key
        XCTAssertFalse(store.isAbortGenerationTrackedForTesting("s_del"))

        store.finishRunForTesting("s_del") // late abort continuation

        XCTAssertFalse(
            store.isAbortGenerationTrackedForTesting("s_del"),
            "finishRun must not recreate a key the deletion path removed"
        )
    }

    /// A vanished session's key is likewise cleared by
    /// `forgetVanishedSession`; a late `session.idle` reaching `finishRun`
    /// must not bring it back.
    func testFinishRunAfterVanishDoesNotResurrectAbortGeneration() {
        let store = SessionStore()
        store.sessions = [Session(id: "s_gone2", title: "gone", directory: nil, time: nil, revert: nil)]
        store.finishRunForTesting("s_gone2")
        XCTAssertTrue(store.isAbortGenerationTrackedForTesting("s_gone2"))

        store.forgetVanishedSessionForTesting("s_gone2")
        // The refresh that detected the vanish also dropped it from the list;
        // a late idle then reaches finishRun for an id the store no longer has.
        store.sessions = []
        store.finishRunForTesting("s_gone2")

        XCTAssertFalse(
            store.isAbortGenerationTrackedForTesting("s_gone2")
        )
    }

    /// `finishRun` for a session the store has never seen must not seed a
    /// key at all (it would leak: no cleanup path knows that id).
    func testFinishRunForUnknownSessionDoesNotSeedAbortGeneration() {
        let store = SessionStore()
        store.finishRunForTesting("s_never_seen")
        XCTAssertFalse(
            store.isAbortGenerationTrackedForTesting("s_never_seen"),
            "an unknown session has no cleanup path; seeding a key would leak"
        )
    }
}

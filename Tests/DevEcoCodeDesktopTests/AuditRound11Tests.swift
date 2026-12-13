import XCTest
@testable import DevEcoCodeDesktop

/// Covers the eleventh audit round: saved-permission schema handling, unified
/// idle teardown, overlapping abort requests, vanished-session send guards,
/// and export filename sanitizing.
@MainActor
final class AuditRound11Tests: XCTestCase {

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

    private func session(_ id: String, title: String = "Session") -> Session {
        Session(id: id, title: title, directory: nil, time: nil, revert: nil)
    }

    private func event(_ json: String) throws -> DevEvent {
        try JSONDecoder.deveco.decode(DevEvent.self, from: Data(json.utf8))
    }

    // MARK: - Saved permission synchronization

    /// A v2 payload whose `action` is the literal decision carries no tool
    /// identity. It must not overwrite the user's local rules with keys that
    /// can never match.
    func testUnreadableSavedPayloadKeepsLocalPermissionRules() {
        AppSettings.savedPermissionRules = ["bash|ls"]
        AppSettings.deniedPermissionRules = ["read|secret"]
        let store = SessionStore()

        store.applySavedPermissionsForTesting([
            SavedPermission(id: "1", projectID: nil, action: "allow", resource: "ls"),
            SavedPermission(id: "2", projectID: nil, action: "DENY", resource: "rm"),
        ])

        XCTAssertEqual(store.savedPermissionRules, ["bash|ls"])
        XCTAssertEqual(store.deniedPermissionRules, ["read|secret"])
    }

    /// A readable payload updates the allow cache and drops any local deny
    /// key the server now allows. Both published mirrors must match the
    /// durable settings, not just one of them.
    func testReadableSavedPayloadUpdatesBothMirrorsAndDropsDenyConflict() {
        AppSettings.savedPermissionRules = ["old|rule"]
        AppSettings.deniedPermissionRules = ["bash|git status", "read|secret"]
        let store = SessionStore()

        store.applySavedPermissionsForTesting([
            SavedPermission(id: "1", projectID: nil, action: "bash", resource: "git status"),
        ])

        XCTAssertEqual(store.savedPermissionRules, ["bash|git status"])
        XCTAssertEqual(store.deniedPermissionRules, ["read|secret"])
        XCTAssertEqual(AppSettings.savedPermissionRules, ["bash|git status"])
        XCTAssertEqual(AppSettings.deniedPermissionRules, ["read|secret"])
    }

    /// ProviderStore posts this notification after applying a server refresh;
    /// the SessionStore mirrors used by permission resolution must both follow
    /// it, including the deny list that `applyServerSavedRules` just pruned.
    func testSavedPermissionNotificationRefreshesBothMirrors() async throws {
        AppSettings.savedPermissionRules = ["bash|ls"]
        AppSettings.deniedPermissionRules = ["read|secret"]
        let store = SessionStore()

        AppSettings.savedPermissionRules = ["bash|git status"]
        AppSettings.deniedPermissionRules = []
        NotificationCenter.default.post(name: .savedPermissionsDidChange, object: nil)
        try await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(store.savedPermissionRules, ["bash|git status"])
        XCTAssertEqual(store.deniedPermissionRules, [])
    }

    // MARK: - Idle teardown

    func testIdleEventClearsRunAndAutoRetryState() throws {
        let store = SessionStore()
        store.sessions = [session("s1")]
        store.select("s1")
        store.markActiveForTesting("s1")
        store.seedAutoRetryForTesting("s1")

        XCTAssertTrue(store.isRunStartedTrackedForTesting("s1"))
        XCTAssertTrue(store.isAutoRetryTrackedForTesting("s1"))

        store.handle(try event(
            #"{"type":"session.idle","properties":{"sessionID":"s1"}}"#
        ))

        XCTAssertFalse(store.isRunStartedTrackedForTesting("s1"))
        XCTAssertFalse(store.isAutoRetryTrackedForTesting("s1"))
        XCTAssertFalse(store.isRetryBadgeTrackedForTesting("s1"))
        XCTAssertFalse(store.isAbortingForTesting("s1"))
    }

    func testIdleStatusClearsRunAndAutoRetryState() throws {
        let store = SessionStore()
        store.sessions = [session("s2")]
        store.handle(try event(
            #"{"type":"session.status","properties":{"sessionID":"s2","status":{"type":"busy"}}}"#
        ))
        store.seedAutoRetryForTesting("s2")

        store.handle(try event(
            #"{"type":"session.status","properties":{"sessionID":"s2","status":{"type":"idle"}}}"#
        ))

        XCTAssertFalse(store.isRunStartedTrackedForTesting("s2"))
        XCTAssertFalse(store.isAutoRetryTrackedForTesting("s2"))
        XCTAssertFalse(store.isRetryBadgeTrackedForTesting("s2"))
    }

    /// A pure status event for a session that never ran must not create an
    /// abort-generation key that only deletion/disconnect would clear.
    func testPureIdleDoesNotSeedAbortGeneration() throws {
        let store = SessionStore()
        store.sessions = [session("s3")]

        store.handle(try event(
            #"{"type":"session.idle","properties":{"sessionID":"s3"}}"#
        ))

        XCTAssertFalse(store.isAbortGenerationTrackedForTesting("s3"))
    }

    // MARK: - Overlapping aborts

    func testOverlappingAbortsKeepFlagUntilLastRequestCompletes() {
        let store = SessionStore()
        store.sessions = [session("s1")]
        store.markActiveForTesting("s1", aborting: true)
        store.markAbortRequestPendingForTesting("s1")
        store.markAbortRequestPendingForTesting("s1")

        XCTAssertEqual(store.pendingAbortCountForTesting("s1"), 2)

        store.completeAbortForTesting("s1")
        XCTAssertTrue(store.isAbortingForTesting("s1"))
        XCTAssertEqual(store.pendingAbortCountForTesting("s1"), 1)

        store.completeAbortForTesting("s1")
        XCTAssertFalse(store.isAbortingForTesting("s1"))
        XCTAssertEqual(store.pendingAbortCountForTesting("s1"), 0)
    }

    func testSendNowDecisionMatrix() {
        XCTAssertEqual(
            sendNowDecision(isLatest: true, latestClearsQueue: false, isAborting: false, isVanished: false),
            .send
        )
        XCTAssertEqual(
            sendNowDecision(isLatest: true, latestClearsQueue: false, isAborting: true, isVanished: false),
            .requeue
        )
        XCTAssertEqual(
            sendNowDecision(isLatest: false, latestClearsQueue: true, isAborting: false, isVanished: false),
            .drop
        )
        XCTAssertEqual(
            sendNowDecision(isLatest: false, latestClearsQueue: false, isAborting: false, isVanished: false),
            .requeue
        )
        XCTAssertEqual(
            sendNowDecision(isLatest: true, latestClearsQueue: false, isAborting: false, isVanished: true),
            .vanished
        )
        XCTAssertEqual(
            sendNowDecision(isLatest: false, latestClearsQueue: true, isAborting: false, isVanished: true),
            .drop
        )
    }

    // MARK: - Vanished sessions

    func testPerformSendRejectsVanishedSelectedSession() {
        let store = SessionStore()
        store.connect(baseURL: URL(string: "http://127.0.0.1:1")!)
        store.sessions = [session("s1")]
        store.select("s1")
        store.forgetVanishedSessionForTesting("s1")

        let prompt = PromptSnapshot(text: "hello", model: nil, variant: nil, agent: nil, attachments: [])
        XCTAssertFalse(store.performSendForTesting(prompt, sessionID: "s1"))
    }

    func testRetryLastPromptReportsVanishedInsteadOfEnqueuing() {
        let store = SessionStore()
        store.connect(baseURL: URL(string: "http://127.0.0.1:1")!)
        store.sessions = [session("s1")]
        store.select("s1")
        store.forgetVanishedSessionForTesting("s1")
        store.setLastSentPromptForTesting(
            PromptSnapshot(text: "hello", model: nil, variant: nil, agent: nil, attachments: []),
            for: "s1"
        )

        store.retryLastPrompt()

        XCTAssertTrue(store.queuedPrompts.isEmpty)
        XCTAssertEqual(
            store.errorMessage,
            NSLocalizedString(
                "This conversation is no longer available on the server. Your draft was kept — start a new session to send it.",
                comment: "send blocked because the selected session vanished from the server"
            )
        )
    }

    func testForgetVanishedSessionClearsRetryAndAbortState() {
        let store = SessionStore()
        store.sessions = [session("s1")]
        store.select("s1")
        store.setLastSentPromptForTesting(
            PromptSnapshot(text: "hello", model: nil, variant: nil, agent: nil, attachments: []),
            for: "s1"
        )
        store.seedAutoRetryForTesting("s1")
        store.markAbortRequestPendingForTesting("s1")

        store.forgetVanishedSessionForTesting("s1")

        XCTAssertFalse(store.isLastSentPromptTrackedForTesting("s1"))
        XCTAssertFalse(store.isAutoRetryTrackedForTesting("s1"))
        XCTAssertEqual(store.pendingAbortCountForTesting("s1"), 0)
        XCTAssertFalse(store.isAbortingForTesting("s1"))
    }

    // MARK: - Export filename

    func testExportFilenameSanitizesSeparatorsAndNewlines() {
        XCTAssertEqual(TranscriptExporter.sanitizedFilename("a/b:c"), "a-b-c.md")
        XCTAssertEqual(TranscriptExporter.sanitizedFilename("line1\nline2"), "line1 line2.md")
        XCTAssertEqual(TranscriptExporter.sanitizedFilename("a\u{0000}b"), "a b.md")
    }

    func testExportFilenameAppendsMarkdownExtensionOnce() {
        XCTAssertEqual(TranscriptExporter.sanitizedFilename("report.md"), "report.md")
        XCTAssertEqual(TranscriptExporter.sanitizedFilename("report.MD"), "report.md")
        XCTAssertEqual(TranscriptExporter.sanitizedFilename("report.md.md"), "report.md")
    }

    func testExportFilenameFallsBackWhenTitleHasNoVisibleCharacters() {
        XCTAssertEqual(
            TranscriptExporter.sanitizedFilename("   "),
            NSLocalizedString("Session", comment: "fallback export filename") + ".md"
        )
        XCTAssertEqual(
            TranscriptExporter.sanitizedFilename("..."),
            NSLocalizedString("Session", comment: "fallback export filename") + ".md"
        )
    }

    func testExportFilenameCapsLongCJKTitleByUTF8Bytes() {
        let name = TranscriptExporter.sanitizedFilename(String(repeating: "中", count: 300))
        XCTAssertLessThanOrEqual(name.utf8.count, 203)
        XCTAssertTrue(name.hasSuffix(".md"))
        XCTAssertGreaterThan(name.count, 1)
    }
}

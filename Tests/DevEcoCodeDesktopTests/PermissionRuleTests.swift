import XCTest
@testable import DevEcoCodeDesktop

/// A permission decision must survive as the user's latest word: denying a
/// call has to stick just like allowing one, and changing your mind must
/// replace the older rule instead of leaving it to answer first.
@MainActor
final class PermissionRuleTests: XCTestCase {

    override func setUp() {
        super.setUp()
        AppSettings.savedPermissionRules = []
        AppSettings.deniedPermissionRules = []
    }

    override func tearDown() {
        AppSettings.savedPermissionRules = []
        AppSettings.deniedPermissionRules = []
        super.tearDown()
    }

    func testDenyIsRememberedAndBlocksLaterRequests() {
        let store = SessionStore()
        store.recordPermissionDecisionForTesting(tool: "bash", patterns: ["ls"], allow: false)

        XCTAssertEqual(
            store.permissionOutcomeForTesting(tool: "bash", patterns: ["ls"]),
            .deny
        )
        // A different command still asks; deny is per action, not per tool.
        XCTAssertEqual(
            store.permissionOutcomeForTesting(tool: "bash", patterns: ["rm -rf build"]),
            .ask
        )
    }

    func testAllowReplacesEarlierDeny() {
        let store = SessionStore()
        store.recordPermissionDecisionForTesting(tool: "bash", patterns: ["ls"], allow: false)
        store.recordPermissionDecisionForTesting(tool: "bash", patterns: ["ls"], allow: true)

        XCTAssertEqual(
            store.permissionOutcomeForTesting(tool: "bash", patterns: ["ls"]),
            .allow
        )
        XCTAssertFalse(store.deniedPermissionRules.contains("bash|ls"))
    }

    func testDenyReplacesEarlierAllow() {
        let store = SessionStore()
        store.recordPermissionDecisionForTesting(tool: "bash", patterns: ["ls"], allow: true)
        store.recordPermissionDecisionForTesting(tool: "bash", patterns: ["ls"], allow: false)

        XCTAssertEqual(
            store.permissionOutcomeForTesting(tool: "bash", patterns: ["ls"]),
            .deny
        )
        XCTAssertFalse(store.savedPermissionRules.contains("bash|ls"))
    }

    func testAllowNeedsEveryPatternInTheRequest() {
        let store = SessionStore()
        store.recordPermissionDecisionForTesting(tool: "bash", patterns: ["ls"], allow: true)

        XCTAssertEqual(
            store.permissionOutcomeForTesting(tool: "bash", patterns: ["ls"]),
            .allow
        )
        // Approving "ls" must not silently approve an extra "rm".
        XCTAssertEqual(
            store.permissionOutcomeForTesting(tool: "bash", patterns: ["ls", "rm"]),
            .ask
        )
    }

    func testDenyOnAnyPatternBlocksTheWholeRequest() {
        let store = SessionStore()
        store.recordPermissionDecisionForTesting(tool: "bash", patterns: ["rm"], allow: false)

        XCTAssertEqual(
            store.permissionOutcomeForTesting(tool: "bash", patterns: ["ls", "rm"]),
            .deny
        )
    }

    func testPatternlessRequestUsesToolWideKey() {
        let store = SessionStore()
        store.recordPermissionDecisionForTesting(tool: "network", patterns: [], allow: true)

        XCTAssertEqual(
            store.permissionOutcomeForTesting(tool: "network", patterns: []),
            .allow
        )
        XCTAssertEqual(
            store.permissionOutcomeForTesting(tool: "network", patterns: ["example.com"]),
            .ask
        )
    }

    func testRevokingDeniedRuleRestoresAsking() {
        let store = SessionStore()
        store.recordPermissionDecisionForTesting(tool: "bash", patterns: ["ls"], allow: false)
        store.revokeDeniedPermissionRule("bash|ls")

        XCTAssertEqual(
            store.permissionOutcomeForTesting(tool: "bash", patterns: ["ls"]),
            .ask
        )
    }

    func testClearDeniedRulesRestoresAsking() {
        let store = SessionStore()
        store.recordPermissionDecisionForTesting(tool: "bash", patterns: ["ls"], allow: false)
        store.recordPermissionDecisionForTesting(tool: "write", patterns: ["Sources/a.swift"], allow: false)
        store.clearDeniedPermissionRules()

        XCTAssertTrue(store.deniedPermissionRules.isEmpty)
        XCTAssertEqual(
            store.permissionOutcomeForTesting(tool: "bash", patterns: ["ls"]),
            .ask
        )
    }

    /// A server saved-allow refresh must not leave the same key in BOTH the
    /// allow and deny lists. The user's newer deny has to win.
    func testServerSavedRulesDropConflictingDenyKeys() {
        let store = SessionStore()
        store.recordPermissionDecisionForTesting(tool: "bash", patterns: ["ls"], allow: false)
        XCTAssertTrue(AppSettings.deniedPermissionRules.contains("bash|ls"))

        // Server reports the same key as an "always allow" (stale on server).
        AppSettings.applyServerSavedRules(["bash|ls"])

        XCTAssertFalse(
            AppSettings.deniedPermissionRules.contains("bash|ls"),
            "a key must not live in both allow and deny lists"
        )
        XCTAssertTrue(AppSettings.savedPermissionRules.contains("bash|ls"))
    }
}

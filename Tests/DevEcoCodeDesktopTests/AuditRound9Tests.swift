import XCTest
@testable import DevEcoCodeDesktop

/// Covers the ninth audit round: the restore rollback state machine, the
/// saved-permission key mapping, and the tool-output slicing rewrite.
final class AuditRound9Tests: XCTestCase {

    // MARK: - Restore rollback path guard

    /// `clearPendingRestoreBackupIfNeeded` deletes a whole directory, so the
    /// containment check must compare on path-component boundaries. A plain
    /// `hasPrefix` also accepts a sibling named `DevEcoCodeDesktop-old`.
    func testSupportDirectoryContainmentRejectsPrefixSiblings() {
        let root = SupportPaths.applicationSupportDirectory
        let sibling = root.deletingLastPathComponent()
            .appendingPathComponent(root.lastPathComponent + "-old", isDirectory: true)

        XCTAssertTrue(ServerManager.isInsideSupportDirectory(root))
        XCTAssertTrue(ServerManager.isInsideSupportDirectory(
            root.appendingPathComponent("deveco-data.pre-restore-ABC", isDirectory: true)
        ))
        XCTAssertFalse(ServerManager.isInsideSupportDirectory(sibling))
        XCTAssertFalse(ServerManager.isInsideSupportDirectory(
            URL(fileURLWithPath: "/tmp/not-ours")
        ))
    }

    func testSupportDirectoryContainmentNormalizesDotSegments() {
        let root = SupportPaths.applicationSupportDirectory
        // `…/DevEcoCodeDesktop/../DevEcoCodeDesktop/x` must still count as ours.
        let dotted = root.appendingPathComponent("..", isDirectory: true)
            .appendingPathComponent(root.lastPathComponent, isDirectory: true)
            .appendingPathComponent("deveco-data", isDirectory: true)
        XCTAssertTrue(ServerManager.isInsideSupportDirectory(dotted))
    }

    // MARK: - Saved permission mapping

    func testEmptySavedListMeansNothingSaved() {
        // An empty list is a genuine "nothing saved" and must still overwrite,
        // otherwise a revoked-everything state never reaches the client.
        XCTAssertEqual(ProviderStore.permissionRules(from: []), [])
    }

    func testSavedPermissionUsesToolAndResourceAsKey() {
        let saved = [
            SavedPermission(id: "1", projectID: nil, action: "bash", resource: "ls"),
            SavedPermission(id: "2", projectID: nil, action: "read", resource: nil),
        ]
        XCTAssertEqual(ProviderStore.permissionRules(from: saved), ["bash|ls", "read|"])
    }

    /// v2 puts the literal decision in `action`. Such a record carries no tool
    /// identity, so keying it as "allow|resource" would store a rule that can
    /// never match a request.
    func testLiteralDecisionActionsAreNotTurnedIntoRules() {
        let saved = [
            SavedPermission(id: "1", projectID: nil, action: "allow", resource: "ls"),
            SavedPermission(id: "2", projectID: nil, action: "DENY", resource: "rm"),
        ]
        XCTAssertNil(
            ProviderStore.permissionRules(from: saved),
            "an unreadable schema must not overwrite the local rule set"
        )
    }

    func testMixedPayloadKeepsTheReadableRecords() {
        let saved = [
            SavedPermission(id: "1", projectID: nil, action: "allow", resource: "ls"),
            SavedPermission(id: "2", projectID: nil, action: "bash", resource: "git status"),
            SavedPermission(id: "3", projectID: nil, action: nil, resource: "x"),
        ]
        XCTAssertEqual(ProviderStore.permissionRules(from: saved), ["bash|git status"])
    }

    // MARK: - Tool output slicing

    func testSliceDoesNotCountTrailingNewlineAsPhantomLine() {
        // A trailing `\n` terminates the last line — it does not start a
        // phantom blank one. The old counting reported "… 1 more lines" for
        // a fully-shown output that merely ended with a newline (terminal
        // and Read output almost always do).
        let text = "a\nb\n"
        let slice = ToolOutputView.slice(text, limit: 2)
        XCTAssertEqual(slice.text, "a\nb\n")
        XCTAssertEqual(slice.hiddenLines, 0)
    }

    func testSliceOneShortOfLimitKeepsEverything() {
        let text = "a\nb\nc"
        let slice = ToolOutputView.slice(text, limit: 4)
        XCTAssertEqual(slice.text, text)
        XCTAssertEqual(slice.hiddenLines, 0)
    }

    func testSliceReportsRemainderForHugeInput() {
        let text = (1...10_000).map { "l\($0)" }.joined(separator: "\n")
        let slice = ToolOutputView.slice(text, limit: 400)
        XCTAssertEqual(slice.hiddenLines, 9_600)
        XCTAssertEqual(slice.text.split(separator: "\n").count, 400)
    }

    func testSliceEmptyString() {
        let slice = ToolOutputView.slice("", limit: 400)
        XCTAssertEqual(slice.text, "")
        XCTAssertEqual(slice.hiddenLines, 0)
        XCTAssertEqual(slice.longestLine, 0)
    }

    func testLongestLineOnlyConsidersVisibleLines() {
        // The wrap decision drives layout for what is actually drawn, so a wide
        // line hidden behind the limit must not force wrapping.
        let text = "short\n" + (1...500).map { _ in "x" }.joined(separator: "\n")
            + "\n" + String(repeating: "z", count: 5_000)
        let slice = ToolOutputView.slice(text, limit: 10)
        XCTAssertEqual(slice.hiddenLines, 492)
        XCTAssertEqual(slice.longestLine, 5)
    }
}

import XCTest
@testable import DevEcoCodeDesktop

/// Covers the per-session changed-file count that drives the sidebar badge. The
/// `session.diff` handler must track every session (so background work is
/// visible) while only the selected session feeds the Review panel's full list.
@MainActor
final class DiffBadgeTests: XCTestCase {
    private func diffEvent(sessionID: String, files: [String]) -> DevEvent {
        DevEvent(
            id: "evt_diff",
            type: "session.diff",
            properties: .object([
                "sessionID": .string(sessionID),
                "diff": .array(files.map { .object(["file": .string($0)]) }),
            ])
        )
    }

    func testBackgroundSessionDiffUpdatesCountWithoutTouchingSelectedList() {
        let store = SessionStore()
        store.selectedSessionID = "ses_selected"
        store.diffs = []

        store.handle(diffEvent(sessionID: "ses_bg", files: ["a.swift", "b.swift"]))

        XCTAssertEqual(store.changedFileCount(for: "ses_bg"), 2)
        XCTAssertTrue(
            store.diffs.isEmpty,
            "a background session must not repaint the selected Review panel"
        )
    }

    func testSelectedSessionDiffUpdatesCountAndList() {
        let store = SessionStore()
        store.selectedSessionID = "ses_sel"

        store.handle(diffEvent(sessionID: "ses_sel", files: ["x.swift"]))

        XCTAssertEqual(store.changedFileCount(for: "ses_sel"), 1)
        XCTAssertEqual(store.diffs.map(\.file), ["x.swift"])
    }

    func testChangedCountIsClearedWhenSessionVanishes() {
        let store = SessionStore()
        store.selectedSessionID = "ses_sel"
        store.handle(diffEvent(sessionID: "ses_bg", files: ["a.swift"]))
        XCTAssertEqual(store.changedFileCount(for: "ses_bg"), 1)

        store.forgetVanishedSessionForTesting("ses_bg")

        XCTAssertEqual(store.changedFileCount(for: "ses_bg"), 0)
        let keys = store.perSessionRuntimeKeysForTesting()
        XCTAssertFalse(
            keys["changedFileCount"]?.contains("ses_bg") ?? true,
            "the count dict must be purged with the rest of the per-session state"
        )
    }

    func testDiffEventForDeletedSessionIsIgnored() {
        let store = SessionStore()
        store.selectedSessionID = "ses_sel"
        store.markSessionDeletedForTesting("ses_gone")

        store.handle(diffEvent(sessionID: "ses_gone", files: ["z.swift"]))

        XCTAssertEqual(
            store.changedFileCount(for: "ses_gone"), 0,
            "a replayed diff for a deleted session must not resurrect a badge"
        )
    }
}

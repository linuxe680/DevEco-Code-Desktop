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

    private func diffEvent(
        sessionID: String,
        additions: [Double],
        deletions: [Double]
    ) -> DevEvent {
        let files = zip(additions, deletions).enumerated().map { index, pair in
            JSONValue.object([
                "file": .string("f\(index).swift"),
                "additions": .number(pair.0),
                "deletions": .number(pair.1),
            ])
        }
        return DevEvent(
            id: "evt_diff_totals",
            type: "session.diff",
            properties: .object([
                "sessionID": .string(sessionID),
                "diff": .array(files),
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

    func testSessionDiffTracksLineTotalsForComposerPill() {
        let store = SessionStore()
        store.selectedSessionID = "ses_sel"

        store.handle(diffEvent(sessionID: "ses_sel", additions: [3, 13], deletions: [1, 10]))

        let totals = store.diffLineTotals(for: "ses_sel")
        XCTAssertEqual(totals.added, 16)
        XCTAssertEqual(totals.deleted, 11)
    }

    func testLineTotalsArePurgedWithSessionAndServerState() {
        let store = SessionStore()
        store.selectedSessionID = "ses_sel"
        store.handle(diffEvent(sessionID: "ses_bg", additions: [5], deletions: [2]))
        XCTAssertEqual(store.diffLineTotals(for: "ses_bg").added, 5)

        store.forgetVanishedSessionForTesting("ses_bg")
        XCTAssertEqual(store.diffLineTotals(for: "ses_bg").added, 0)

        store.handle(diffEvent(sessionID: "ses_bg", additions: [5], deletions: [2]))
        store.clearStaleServerStateForTesting()
        XCTAssertEqual(store.diffLineTotals(for: "ses_bg").deleted, 0)
        XCTAssertFalse(
            store.perSessionRuntimeKeysForTesting()["diffLineTotals"]?.contains("ses_bg") ?? true
        )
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

    /// `applyDiffSnapshot` is the single entry point both the SSE `session.diff`
    /// handler and the REST `loadDiff` use. Covering it here pins the contract
    /// for both call sites without needing a live server.
    func testApplyDiffSnapshotTracksCountAndSelectedList() {
        let store = SessionStore()
        store.selectedSessionID = "ses_sel"

        store.applyDiffSnapshot([FileDiff(file: "a.swift", patch: nil, additions: nil, deletions: nil, status: nil)], for: "ses_bg")
        XCTAssertEqual(store.changedFileCount(for: "ses_bg"), 1)
        XCTAssertTrue(store.diffs.isEmpty, "background snapshot must not repaint the selected list")

        store.applyDiffSnapshot(
            [
                FileDiff(file: "x.swift", patch: nil, additions: nil, deletions: nil, status: nil),
                FileDiff(file: "y.swift", patch: nil, additions: nil, deletions: nil, status: nil),
            ],
            for: "ses_sel"
        )
        XCTAssertEqual(store.changedFileCount(for: "ses_sel"), 2)
        XCTAssertEqual(store.diffs.map(\.file), ["x.swift", "y.swift"])
    }

    func testClearStaleServerStateClearsChangedCount() {
        let store = SessionStore()
        store.selectedSessionID = "ses_sel"
        store.handle(diffEvent(sessionID: "ses_bg", files: ["a.swift", "b.swift"]))
        XCTAssertEqual(store.changedFileCount(for: "ses_bg"), 2)

        store.clearStaleServerStateForTesting()

        XCTAssertEqual(store.changedFileCount(for: "ses_bg"), 0)
        XCTAssertFalse(
            store.perSessionRuntimeKeysForTesting()["changedFileCount"]?.contains("ses_bg") ?? true
        )
    }
}

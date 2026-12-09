import XCTest
import Combine
@testable import DevEcoCodeDesktop

/// Covers the `DiffStore` extraction: state lives on the sub-store, but
/// `SessionStore.diffs`/`vcsStatus` passthroughs still read it and observers of
/// `SessionStore` are invalidated when the sub-store changes.
@MainActor
final class DiffStoreTests: XCTestCase {
    private func diff(_ file: String) -> FileDiff {
        FileDiff(file: file, patch: nil, additions: nil, deletions: nil, status: nil)
    }

    func testPassthroughWriteReachesStoreAndPublishes() {
        let store = SessionStore()
        var changes = 0
        let sub = store.objectWillChange.sink { _ in changes += 1 }

        store.diffs = [diff("a.swift"), diff("b.swift")]

        XCTAssertEqual(store.diffStore.diffs.map(\.file), ["a.swift", "b.swift"])
        XCTAssertEqual(store.diffs.map(\.file), ["a.swift", "b.swift"])
        XCTAssertGreaterThan(changes, 0, "a diff-store change must reach SessionStore observers")
        withExtendedLifetime(sub) {}
    }

    func testClearAllDropsEveryField() {
        let store = SessionStore()
        store.diffs = [diff("x.swift")]
        store.isLoadingDiff = true
        store.diffStore.clearAll()
        XCTAssertTrue(store.diffs.isEmpty)
        XCTAssertTrue(store.vcsStatus.isEmpty)
        XCTAssertTrue(store.vcsDiffs.isEmpty)
        XCTAssertFalse(store.isLoadingDiff)
    }

    func testApplyDiffSnapshotUpdatesCountAndSelectedList() {
        let store = SessionStore()
        store.selectedSessionID = "ses_a"
        store.applyDiffSnapshot([diff("m.swift")], for: "ses_a")
        XCTAssertEqual(store.diffs.map(\.file), ["m.swift"])
        XCTAssertEqual(store.changedFileCount(for: "ses_a"), 1)
    }
}

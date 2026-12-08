import XCTest
import Combine
@testable import DevEcoCodeDesktop

/// Covers the `UsageStore` extraction: state lives on the sub-store, but
/// `SessionStore` must still publish when it changes so views observing only
/// `SessionStore` keep updating.
@MainActor
final class UsageStoreTests: XCTestCase {
    func testUsagePassthroughReflectsEmptyStore() {
        let store = SessionStore()
        XCTAssertNil(store.usage)
        XCTAssertNil(store.usageStore.summary)
    }

    func testUsageResetForwardsObjectWillChangeToStore() {
        let store = SessionStore()
        var storeChanges = 0
        let subscription = store.objectWillChange.sink { _ in storeChanges += 1 }

        // No live server here, so drive the sub-store directly. The point is
        // that a change confined to `usageStore` still invalidates observers of
        // `SessionStore` (otherwise the usage pane would go stale).
        store.usageStore.reset()

        XCTAssertEqual(storeChanges, 1, "a usage-store change must reach SessionStore observers")
        withExtendedLifetime(subscription) {}
    }
}

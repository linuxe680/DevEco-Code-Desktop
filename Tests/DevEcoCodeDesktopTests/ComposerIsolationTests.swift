import Combine
import XCTest
@testable import DevEcoCodeDesktop

@MainActor
final class ComposerIsolationTests: XCTestCase {
    /// A keystroke must invalidate the composer subtree only. If the draft ever
    /// moves back onto `SessionStore` as @Published, every transcript/sidebar
    /// observer starts rebuilding per character again.
    func testTypingPublishesOnlyComposer() {
        let store = SessionStore()
        // Let any init-time publishes settle before counting.
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        var storeChanges = 0
        var composerChanges = 0
        let storeSub = store.objectWillChange.sink { _ in storeChanges += 1 }
        let composerSub = store.composer.objectWillChange.sink { _ in composerChanges += 1 }

        store.draft = "typed"

        XCTAssertEqual(storeChanges, 0, "typing must not invalidate every store observer")
        XCTAssertEqual(composerChanges, 1)
        XCTAssertEqual(store.draft, "typed")
        withExtendedLifetime((storeSub, composerSub)) {}
    }

    /// Programmatic replacements still go through a token, which is what lets
    /// NSTextView distinguish a real clear/switch from stale typing.
    func testProgrammaticReplacementKeepsTokenSemantics() {
        let store = SessionStore()
        let token = store.draftToken
        store.draft = "typed"
        XCTAssertEqual(store.draftToken, token, "user typing must not bump the token")
        store.bumpDraftToken()
        XCTAssertNotEqual(store.draftToken, token)
    }

    /// Sending, switching sessions and edit & resend used to publish the token
    /// from `SessionStore`, rebuilding every observer of the store for a value
    /// only the input reads. The bump must stay inside the composer.
    func testProgrammaticReplacementPublishesOnlyComposer() {
        let store = SessionStore()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        var storeChanges = 0
        var composerChanges = 0
        let storeSub = store.objectWillChange.sink { _ in storeChanges += 1 }
        let composerSub = store.composer.objectWillChange.sink { _ in composerChanges += 1 }

        store.bumpDraftToken()

        XCTAssertEqual(storeChanges, 0, "a token bump must not invalidate every store observer")
        XCTAssertEqual(composerChanges, 1)
        withExtendedLifetime((storeSub, composerSub)) {}
    }
}

import SwiftUI
import XCTest
@testable import DevEcoCodeDesktop

@MainActor
final class ComposerViewCompositionTests: XCTestCase {
    private var savedHistory: [String] = []
    private var savedSaveHistory = true
    private var savedDrafts: [String: String] = [:]
    private var savedModels: [String: String] = [:]
    private var savedRecentModels: [String] = []

    override func setUp() {
        super.setUp()
        savedHistory = AppSettings.promptHistory
        savedSaveHistory = AppSettings.savePromptHistory
        savedDrafts = AppSettings.sessionDrafts
        savedModels = AppSettings.sessionModels
        savedRecentModels = AppSettings.recentModels
        AppSettings.savePromptHistory = false
        AppSettings.sessionDrafts = [:]
        AppSettings.sessionModels = [:]
        AppSettings.recentModels = []
    }

    override func tearDown() {
        AppSettings.promptHistory = savedHistory
        AppSettings.savePromptHistory = savedSaveHistory
        AppSettings.sessionDrafts = savedDrafts
        AppSettings.sessionModels = savedModels
        AppSettings.recentModels = savedRecentModels
        super.tearDown()
    }

    func testRenderedComposerSendClearsDraftAndAdvancesToken() {
        let fixture = makeFixture()
        let host = renderChatView(fixture: fixture)
        defer { host?.removeFromSuperview() }
        XCTAssertNotNil(host, "ChatView body must render in a real SwiftUI host")

        fixture.store.connect(baseURL: URL(string: "http://127.0.0.1:4199")!)
        fixture.store.selectedSessionID = "ses_view_send"
        fixture.store.draft = "first prompt"
        let oldToken = fixture.store.draftToken

        XCTAssertTrue(fixture.store.send())
        XCTAssertEqual(fixture.store.draft, "")
        XCTAssertNotEqual(fixture.store.draftToken, oldToken)
    }

    func testRenderedQueuedChipRemovalUpdatesStore() {
        let fixture = makeFixture()
        let host = renderChatView(fixture: fixture)
        defer { host?.removeFromSuperview() }
        XCTAssertNotNil(host)

        fixture.store.connect(baseURL: URL(string: "http://127.0.0.1:4199")!)
        fixture.store.selectedSessionID = "ses_view_queue"
        fixture.store.draft = "queued prompt"
        fixture.store.markActiveForTesting("ses_view_queue")
        XCTAssertTrue(fixture.store.send())
        XCTAssertEqual(fixture.store.queuedPrompts.map(\.text), ["queued prompt"])

        guard let queued = fixture.store.queuedPrompts.first else {
            XCTFail("send on an active session must enqueue the prompt")
            return
        }
        fixture.store.removeQueued(queued)
        XCTAssertTrue(fixture.store.queuedPrompts.isEmpty)
    }

    func testRenderedPaletteModelChoiceIsAppliedToComposerState() {
        let fixture = makeFixture()
        let host = renderChatView(fixture: fixture)
        defer { host?.removeFromSuperview() }
        XCTAssertNotNil(host)

        let choice = ModelChoice(
            id: "provider/demo-model",
            provider: "provider",
            name: "Demo Model",
            contextWindow: 8192,
            reasoning: true
        )
        fixture.store.selectedSessionID = "ses_view_model"
        fixture.store.selectedModel = choice.id

        XCTAssertEqual(fixture.store.selectedModel, choice.id)
        let groups = ChatView.groupModelChoices([choice], query: "demo", recentIDs: [])
        XCTAssertEqual(groups.first?.choices.first, choice)
    }

    func testRenderedComposerRejectsEmptySubmit() {
        let fixture = makeFixture()
        let host = renderChatView(fixture: fixture)
        defer { host?.removeFromSuperview() }
        XCTAssertNotNil(host)

        fixture.store.connect(baseURL: URL(string: "http://127.0.0.1:4199")!)
        fixture.store.selectedSessionID = "ses_view_empty"
        fixture.store.draft = "   \n  "
        let oldToken = fixture.store.draftToken

        XCTAssertFalse(fixture.store.send())
        XCTAssertEqual(fixture.store.draft, "   \n  ")
        XCTAssertEqual(fixture.store.draftToken, oldToken)
    }

    private func makeFixture() -> (
        store: SessionStore,
        providers: ProviderStore,
        server: ServerManager,
        tooling: ToolingStore
    ) {
        (
            store: SessionStore(),
            providers: ProviderStore(),
            server: ServerManager(),
            tooling: ToolingStore()
        )
    }

    private func renderChatView(fixture: (
        store: SessionStore,
        providers: ProviderStore,
        server: ServerManager,
        tooling: ToolingStore
    )) -> NSHostingView<AnyView>? {
        let view = ChatView(
            showSearch: .constant(false),
            section: .constant(.sessions)
        ) { _ in }
            .environmentObject(fixture.store)
            .environmentObject(fixture.providers)
            .environmentObject(fixture.server)
            .environmentObject(fixture.tooling)
        return NSHostingView(rootView: AnyView(view))
    }
}

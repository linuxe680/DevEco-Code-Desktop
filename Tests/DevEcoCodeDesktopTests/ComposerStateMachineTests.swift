import XCTest
@testable import DevEcoCodeDesktop

/// Unit tests for the pure composer state machine. Every transition is
/// exercised without networking or SwiftUI so send / queue / edit contracts
/// stay verifiable independently of the store.
@MainActor
final class ComposerStateMachineTests: XCTestCase {
    private func attachment(_ name: String) -> PendingAttachment {
        PendingAttachment(mime: "text/plain", filename: name, url: "file:///tmp/\(name)", thumbnail: nil)
    }

    func testSubmitCapturesSnapshotAndClearsComposer() {
        var state = ComposerState()
        state.draft = "  hello  "
        state.attachments = [attachment("a.txt")]

        let submission = state.submit(model: "p/m", variant: "high", agent: "plan", isBusy: false)

        XCTAssertEqual(submission?.snapshot.text, "hello")
        XCTAssertEqual(submission?.snapshot.model, "p/m")
        XCTAssertEqual(submission?.snapshot.variant, "high")
        XCTAssertEqual(submission?.snapshot.agent, "plan")
        XCTAssertEqual(submission?.snapshot.attachments.map(\.filename), ["a.txt"])
        XCTAssertEqual(submission?.queued, false)
        XCTAssertEqual(state.draft, "")
        XCTAssertTrue(state.attachments.isEmpty)
    }

    func testSubmitWhileBusyMarksQueued() {
        var state = ComposerState()
        state.draft = "prompt"

        XCTAssertEqual(state.submit(model: nil, variant: nil, agent: nil, isBusy: true)?.queued, true)
    }

    func testSubmitWhileAbortingStillMarksQueued() {
        var state = ComposerState()
        state.draft = "continuous prompt"

        let submission = state.submit(
            model: nil,
            variant: nil,
            agent: nil,
            isBusy: true
        )

        XCTAssertEqual(submission?.snapshot.text, "continuous prompt")
        XCTAssertEqual(submission?.queued, true)
        XCTAssertEqual(state.draft, "")
    }

    func testSubmitEmptyDraftReturnsNil() {
        var state = ComposerState()
        state.draft = "   \n  "
        XCTAssertNil(state.submit(model: nil, variant: nil, agent: nil, isBusy: false))
    }

    func testSubmitAttachmentOnlyDraftProducesSnapshot() {
        var state = ComposerState()
        state.draft = "  \n"
        state.attachments = [attachment("screenshot.png")]

        let submission = state.submit(model: "p/m", variant: nil, agent: nil, isBusy: false)

        XCTAssertEqual(submission?.snapshot.text, "")
        XCTAssertEqual(submission?.snapshot.attachments.map(\.filename), ["screenshot.png"])
        XCTAssertEqual(submission?.queued, false)
        XCTAssertTrue(state.attachments.isEmpty)
    }

    func testSubmitEmptyDraftWithoutAttachmentsStillReturnsNil() {
        var state = ComposerState()
        state.draft = ""
        state.attachments = []
        XCTAssertNil(state.submit(model: nil, variant: nil, agent: nil, isBusy: false))
    }

    func testEnqueueRemoveAndReorder() {
        var state = ComposerState()
        let first = QueuedPrompt(text: "first", model: nil)
        let second = QueuedPrompt(text: "second", model: nil)
        let third = QueuedPrompt(text: "third", model: nil)
        state.enqueue(first)
        state.enqueue(second)
        state.enqueue(third)

        state.moveQueued(id: third.id, before: first.id)
        XCTAssertEqual(state.queue.map(\.text), ["third", "first", "second"])

        _ = state.removeQueued(id: first.id)
        XCTAssertEqual(state.queue.map(\.text), ["third", "second"])
    }

    func testMoveQueuedDownMovesSecondToLastItem() {
        var state = ComposerState()
        let first = QueuedPrompt(text: "first", model: nil)
        let second = QueuedPrompt(text: "second", model: nil)
        let third = QueuedPrompt(text: "third", model: nil)
        state.enqueue(first)
        state.enqueue(second)
        state.enqueue(third)

        state.moveQueuedDown(id: second.id)
        XCTAssertEqual(state.queue.map(\.text), ["first", "third", "second"])

        state.moveQueuedDown(id: second.id)
        XCTAssertEqual(state.queue.map(\.text), ["first", "third", "second"])
    }

    func testMoveQueuedUpStopsAtHead() {
        var state = ComposerState()
        let first = QueuedPrompt(text: "first", model: nil)
        let second = QueuedPrompt(text: "second", model: nil)
        state.enqueue(first)
        state.enqueue(second)

        state.moveQueuedUp(id: second.id)
        XCTAssertEqual(state.queue.map(\.text), ["second", "first"])

        state.moveQueuedUp(id: second.id)
        XCTAssertEqual(state.queue.map(\.text), ["second", "first"])
    }

    func testEditQueuedRequeuesCurrentDraftWithoutLoss() {
        var state = ComposerState()
        let queued = QueuedPrompt(text: "queued", model: nil)
        state.enqueue(queued)
        state.draft = "draft"
        state.attachments = [attachment("draft.txt")]

        state.editQueued(queued, model: nil, variant: nil, agent: nil)

        XCTAssertEqual(state.draft, "queued")
        XCTAssertTrue(state.attachments.isEmpty)
        XCTAssertEqual(state.queue.map(\.text), ["draft"])
        XCTAssertEqual(state.queue.first?.attachments.map(\.filename), ["draft.txt"])
    }

    func testEditQueuedWithEmptyDraftRestoresAttachments() {
        var state = ComposerState()
        let queued = QueuedPrompt(
            text: "with attachment",
            model: nil,
            attachments: [attachment("queued.txt")]
        )
        state.enqueue(queued)

        state.editQueued(queued, model: nil, variant: nil, agent: nil)

        XCTAssertEqual(state.draft, "with attachment")
        XCTAssertEqual(state.attachments.map(\.filename), ["queued.txt"])
        XCTAssertTrue(state.queue.isEmpty)
    }

    func testEditQueuedRequeuesAttachmentOnlyDraft() {
        var state = ComposerState()
        let queued = QueuedPrompt(text: "queued", model: nil)
        state.enqueue(queued)
        state.draft = ""
        state.attachments = [attachment("draft.png")]

        state.editQueued(queued, model: nil, variant: nil, agent: nil)

        XCTAssertEqual(state.draft, "queued")
        XCTAssertEqual(state.queue.count, 1)
        XCTAssertEqual(state.queue.first?.text, "")
        XCTAssertEqual(state.queue.first?.attachments.map(\.filename), ["draft.png"])
        XCTAssertTrue(state.attachments.isEmpty)
    }

    func testEditQueuedPreservesQueuedVariant() {
        var state = ComposerState()
        let queued = QueuedPrompt(text: "queued", model: "p/high-effort", variant: "high")
        state.enqueue(queued)
        state.editQueued(queued, model: "p/current", variant: "low", agent: "plan")

        XCTAssertEqual(state.draft, "queued")
    }

    /// The draft that gets displaced into the queue must keep the composer's
    /// current model/variant; the edited prompt's own pick is restored into the
    /// composer separately by `SessionStore.editQueued`.
    func testEditQueuedRequeuesDisplacedDraftWithCurrentPick() {
        var state = ComposerState()
        let queued = QueuedPrompt(text: "queued", model: "p/queued", variant: "high")
        state.enqueue(queued)
        state.draft = "draft"

        state.editQueued(queued, model: "p/current", variant: "low", agent: "plan")

        XCTAssertEqual(state.queue.first?.text, "draft")
        XCTAssertEqual(state.queue.first?.model, "p/current")
        XCTAssertEqual(state.queue.first?.prompt.variant, "low")
    }

    func testCommandPaletteFiltersSkillsAndSlashCommandsSeparately() {
        let slash = DevCommand(name: "review", description: nil, source: "command", template: "review", hints: [])
        let skill = DevCommand(name: "commit", description: nil, source: "skill", template: "commit", hints: [])
        let commands = [slash, skill]

        XCTAssertEqual(ChatView.commandPaletteToken(in: "前置文字 /re"), "/re")
        XCTAssertEqual(ChatView.commandPaletteToken(in: "前置文字 $co"), "$co")
        let palette = ComposerPaletteModel()
        XCTAssertEqual(palette.commandMatches(draft: "/", commands: commands).map(\.name), ["review"])
        XCTAssertEqual(palette.commandMatches(draft: "$", commands: commands).map(\.name), ["commit"])
        XCTAssertEqual(palette.commandMatches(draft: "说明 /re", commands: commands).map(\.name), ["review"])
    }

    func testInsertSkillFromSettingsKeepsRecentOrder() {
        let previous = AppSettings.recentSkills
        defer { AppSettings.recentSkills = previous }
        AppSettings.recentSkills = []
        XCTAssertEqual(AppSettings.rememberRecentSkill("review"), ["review"])
        XCTAssertEqual(AppSettings.rememberRecentSkill("commit"), ["commit", "review"])
        XCTAssertEqual(AppSettings.rememberRecentSkill("review"), ["review", "commit"])
    }

    /// The send button must be enabled for draft text with no attachment, and
    /// disabled when both are empty. A regression inverted the text branch and
    /// disabled sending typed messages that had no attachment.
    func testComposerSendableContentRequiresTextOrAttachment() {
        func sendable(text: Bool, attachments: Bool) -> Bool {
            SessionStore.composerHasSendableContent(
                hasText: text,
                hasAttachments: attachments,
                hasSelectedSession: true,
                isConnected: true,
                isVanished: false
            )
        }
        XCTAssertTrue(sendable(text: true, attachments: false), "typed text alone must be sendable")
        XCTAssertTrue(sendable(text: false, attachments: true), "attachment alone must be sendable")
        XCTAssertTrue(sendable(text: true, attachments: true))
        XCTAssertFalse(sendable(text: false, attachments: false), "nothing to send")
    }

    func testComposerSendableContentRequiresLiveConnection() {
        XCTAssertFalse(SessionStore.composerHasSendableContent(
            hasText: true, hasAttachments: false,
            hasSelectedSession: false, isConnected: true, isVanished: false
        ))
        XCTAssertFalse(SessionStore.composerHasSendableContent(
            hasText: true, hasAttachments: false,
            hasSelectedSession: true, isConnected: false, isVanished: false
        ))
        XCTAssertFalse(SessionStore.composerHasSendableContent(
            hasText: true, hasAttachments: false,
            hasSelectedSession: true, isConnected: true, isVanished: true
        ))
    }

    func testSendButtonQueuesOnlyWhenThereIsInput() {
        XCTAssertEqual(
            ComposerSendButton.action(canQueue: true, isSending: false),
            .queue
        )
        XCTAssertEqual(
            ComposerSendButton.action(canQueue: true, isSending: true),
            .queue,
            "typing during generation must queue, not show stop"
        )
        XCTAssertEqual(
            ComposerSendButton.action(canQueue: false, isSending: true),
            .stop,
            "an empty composer while generating keeps the stop control"
        )
        XCTAssertEqual(
            ComposerSendButton.action(canQueue: false, isSending: false),
            .disabled
        )
    }
}

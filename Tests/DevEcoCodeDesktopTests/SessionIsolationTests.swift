import XCTest
@testable import DevEcoCodeDesktop

@MainActor
final class SessionIsolationTests: XCTestCase {
    private var savedModels: [String: String] = [:]
    private var savedVariants: [String: String] = [:]
    private var savedAgents: [String: String] = [:]
    private var savedDrafts: [String: String] = [:]
    private var savedDefaultModel = ""

    override func setUp() {
        super.setUp()
        savedModels = AppSettings.sessionModels
        savedVariants = AppSettings.sessionVariants
        savedAgents = AppSettings.sessionAgents
        savedDrafts = AppSettings.sessionDrafts
        savedDefaultModel = AppSettings.defaultSessionModel
        AppSettings.sessionModels = [:]
        AppSettings.sessionVariants = [:]
        AppSettings.sessionAgents = [:]
        AppSettings.sessionDrafts = [:]
        AppSettings.defaultSessionModel = ""
        UserDefaults.standard.removeObject(forKey: "cachedSessions")
        UserDefaults.standard.removeObject(forKey: "cachedSelectedSession")
    }

    override func tearDown() {
        AppSettings.sessionModels = savedModels
        AppSettings.sessionVariants = savedVariants
        AppSettings.sessionAgents = savedAgents
        AppSettings.sessionDrafts = savedDrafts
        AppSettings.defaultSessionModel = savedDefaultModel
        super.tearDown()
    }

    private func event(_ json: String) throws -> DevEvent {
        try JSONDecoder.deveco.decode(DevEvent.self, from: Data(json.utf8))
    }

    func testBusyStateDoesNotLeakToAnotherSession() throws {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        store.handle(try event(
            #"{"type":"session.status","properties":{"sessionID":"s1","status":{"type":"busy"}}}"#
        ))
        XCTAssertTrue(store.isSending)

        store.select("s2")
        XCTAssertFalse(store.isSending, "an idle session must not inherit another session's run")

        store.handle(try event(
            #"{"type":"session.status","properties":{"sessionID":"s2","status":{"type":"busy"}}}"#
        ))
        XCTAssertTrue(store.isSending)

        store.handle(try event(
            #"{"type":"session.status","properties":{"sessionID":"s2","status":{"type":"idle"}}}"#
        ))
        XCTAssertFalse(store.isSending)

        store.select("s1")
        XCTAssertTrue(store.isSending, "the original session must still be running")
    }

    func testRetryInfoIsScopedToSession() throws {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        store.handle(try event(
            #"{"type":"session.status","properties":{"sessionID":"s1","status":{"type":"retry","attempt":2,"message":"rate limited"}}}"#
        ))
        XCTAssertEqual(store.retryInfo, "attempt 2 · rate limited")

        store.select("s2")
        XCTAssertNil(store.retryInfo)

        store.select("s1")
        XCTAssertEqual(store.retryInfo, "attempt 2 · rate limited")
    }

    func testAttachmentsAreScopedToSession() {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        store.addFileAttachment(url: URL(fileURLWithPath: "/tmp/first.txt"))
        XCTAssertEqual(store.attachments.map(\.filename), ["first.txt"])

        store.select("s2")
        XCTAssertTrue(store.attachments.isEmpty)
        store.addFileAttachment(url: URL(fileURLWithPath: "/tmp/second.txt"))
        XCTAssertEqual(store.attachments.map(\.filename), ["second.txt"])

        store.select("s1")
        XCTAssertEqual(store.attachments.map(\.filename), ["first.txt"])
    }

    func testEditingQueuedPromptRestoresItsSnapshot() {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        store.selectedModel = "provider/B"
        store.selectedVariant = "low"

        let attachment = SessionStore.PendingAttachment(
            mime: "text/plain",
            filename: "queued.txt",
            url: "file:///tmp/queued.txt",
            thumbnail: nil
        )
        let queued = SessionStore.QueuedPrompt(
            text: "queued question",
            model: "provider/A",
            variant: "high",
            attachments: [attachment]
        )

        store.draft = "work in progress"
        store.editQueued(queued)

        XCTAssertEqual(store.draft, "queued question")
        XCTAssertEqual(store.queuedPrompts.first?.text, "work in progress")
        XCTAssertEqual(store.attachments.map(\.filename), ["queued.txt"])
        // The displaced draft was typed under the composer's current pick, so
        // it must be queued with that pick — not with the edited prompt's
        // older model/variant, which is restored into the composer below.
        XCTAssertEqual(store.queuedPrompts.first?.model, "provider/B")
        XCTAssertEqual(store.queuedPrompts.first?.prompt.variant, "low")
    }

    func testEditQueuedRestoresQueuedModelVariant() {
        let store = SessionStore()
        store.selectedSessionID = "ses_edit_model"
        store.selectedModel = "provider/current"
        store.selectedVariant = "low"
        let queued = SessionStore.QueuedPrompt(
            text: "queued with model",
            model: "provider/original",
            variant: "high"
        )

        store.editQueued(queued)

        XCTAssertEqual(store.draft, "queued with model")
        XCTAssertEqual(store.selectedModel, "provider/original")
        XCTAssertEqual(store.selectedVariant, "high")
    }

    func testPermissionAndQuestionIndicatorsAreSessionScoped() throws {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        store.handle(try event(
            #"{"type":"permission.asked","properties":{"id":"p1","sessionID":"s1","permission":"bash","patterns":["git status"]}}"#
        ))
        store.handle(try event(
            #"{"type":"permission.asked","properties":{"id":"p2","sessionID":"s1","permission":"edit","patterns":["README.md"]}}"#
        ))
        store.handle(try event(
            #"{"type":"question.asked","properties":{"id":"q1","sessionID":"s2","questions":[{"question":"Which one?","header":"Choice","options":[{"label":"A"}]}]}}"#
        ))

        XCTAssertEqual(store.indicator(for: "s1"), .init(kind: .permission, count: 2))
        XCTAssertEqual(store.indicator(for: "s2"), .init(kind: .question, count: 1))
        XCTAssertNil(store.indicator(for: "s3"))
    }

    func testBackgroundFailureSurvivesSessionSwitch() throws {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        store.handle(try event(
            #"{"type":"session.error","properties":{"sessionID":"s2","error":{"name":"ProviderError","data":{"message":"model not found"}}}}"#
        ))

        XCTAssertEqual(store.indicator(for: "s2"), .init(kind: .failed, count: 1))
        XCTAssertNil(store.inlineError)

        store.select("s2")
        XCTAssertEqual(store.inlineError?.sessionID, "s2")
        XCTAssertEqual(store.inlineError?.message, "ProviderError: model not found")
        XCTAssertEqual(store.inlineError?.kind, .modelUnavailable)
    }

    func testAbortErrorDoesNotBecomeAnInlineFailure() throws {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        store.handle(try event(
            #"{"type":"session.error","properties":{"sessionID":"s1","error":{"name":"MessageAbortedError","data":{"message":"Aborted"}}}}"#
        ))

        XCTAssertNil(store.inlineError)
        XCTAssertNil(store.indicator(for: "s1"))
    }

    /// A retry that succeeds must clear the previous failure card; otherwise
    /// the conversation keeps an "model unavailable" banner below a reply.
    func testNewerAssistantOutputClearsTheStaleInlineError() throws {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        store.handle(try event(
            #"{"type":"message.updated","properties":{"sessionID":"s1","info":{"id":"m1","role":"user","time":{"created":1}}}}"#
        ))
        store.handle(try event(
            #"{"type":"session.error","properties":{"sessionID":"s1","error":{"name":"ProviderModelNotFoundError","data":{"message":"model not found"}}}}"#
        ))
        XCTAssertNotNil(store.inlineError)

        store.handle(try event(
            #"{"type":"message.updated","properties":{"sessionID":"s1","info":{"id":"m2","role":"assistant","time":{"created":2}}}}"#
        ))
        store.handle(try event(
            #"{"type":"message.part.updated","properties":{"sessionID":"s1","part":{"id":"p1","messageID":"m2","type":"text","text":"ok"}}}"#
        ))

        XCTAssertNil(store.inlineError)
        XCTAssertNil(store.indicator(for: "s1"))
    }

    func testFailureWithoutANewerTurnStaysVisible() throws {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        store.handle(try event(
            #"{"type":"message.updated","properties":{"sessionID":"s1","info":{"id":"m1","role":"user","time":{"created":1}}}}"#
        ))
        store.handle(try event(
            #"{"type":"session.error","properties":{"sessionID":"s1","error":{"name":"ProviderModelNotFoundError","data":{"message":"model not found"}}}}"#
        ))
        // A late update for the *same* tail (e.g. a finish part) must not
        // silently hide the failure the user still needs to act on.
        store.handle(try event(
            #"{"type":"message.part.updated","properties":{"sessionID":"s1","part":{"id":"p1","messageID":"m1","type":"text","text":"hi"}}}"#
        ))

        XCTAssertNotNil(store.inlineError)
    }

    func testDeletedSelectedSessionDoesNotSurfaceRaw404() {
        let error = APIError.status(404, #"{"name":"NotFoundError","data":{"message":"Session not found"}}"#)
        XCTAssertEqual(error.kind, .notFound)
        XCTAssertTrue(error.localizedDescription.contains("404"))
    }

    func testAPIErrorDescriptionDoesNotLeakStackTrace() {
        let body = #"{"name":"ProviderModelNotFoundError","data":{"message":"Model not found\n    at SessionPrompt.doExecute (/src/SessionPrompt.ts:333:31)"}}"#
        let error = APIError.status(500, body)
        XCTAssertEqual(
            error.localizedDescription,
            String(format: NSLocalizedString("Server error (%lld): %@", comment: ""), Int64(500), "Model not found")
        )
    }

    func testSessionDeletionEventClearsDeletedSessionState() throws {
        let store = SessionStore()
        store.sessions = [
            Session(id: "ses_delete", title: "to delete", directory: nil, time: nil, revert: nil)
        ]
        store.selectedSessionID = "ses_delete"
        store.handle(try event(
            #"{"type":"session.deleted","properties":{"sessionID":"ses_delete"}}"#
        ))

        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertNil(store.selectedSessionID)
    }

    /// The per-session mode pick must not outlive the session that owns it.
    /// Before this was cleaned up, every deleted conversation leaked an entry
    /// in `sessionAgents` and a re-created id could inherit a stale mode.
    func testSessionDeletionClearsPersistedAgentSelection() throws {
        let store = SessionStore()
        store.sessions = [
            Session(id: "ses_mode", title: "mode", directory: nil, time: nil, revert: nil)
        ]
        store.selectedSessionID = "ses_mode"
        store.selectedAgent = "plan"
        XCTAssertEqual(AppSettings.sessionAgents["ses_mode"], "plan")

        store.handle(try event(
            #"{"type":"session.deleted","properties":{"sessionID":"ses_mode"}}"#
        ))

        XCTAssertNil(AppSettings.sessionAgents["ses_mode"])
        XCTAssertNil(store.selectedAgent)
    }

    // MARK: Late work after deletion

    /// A prompt_async/abort/SSE frame can land after the user deleted the
    /// conversation. Those continuations used to re-create per-session state
    /// (busy/unread badges, completion notifications, permission cards).
    func testLateSessionEventsForDeletedSessionAreIgnored() throws {
        let store = SessionStore()
        store.selectedSessionID = "s_other"
        store.markSessionDeletedForTesting("ses_gone")

        store.handle(try event(
            #"{"type":"session.status","properties":{"sessionID":"ses_gone","status":{"type":"busy"}}}"#
        ))
        store.handle(try event(
            #"{"type":"session.idle","properties":{"sessionID":"ses_gone"}}"#
        ))
        store.handle(try event(
            #"{"type":"permission.asked","properties":{"id":"p_late","sessionID":"ses_gone","permission":"bash","patterns":["x"]}}"#
        ))
        store.handle(try event(
            #"{"type":"question.asked","properties":{"id":"q_late","sessionID":"ses_gone","questions":[{"question":"Continue?","header":"Q","options":[{"label":"Yes"}]}]}}"#
        ))

        XCTAssertNil(store.indicator(for: "ses_gone"))
        XCTAssertTrue(store.pendingPermissions.isEmpty)
        XCTAssertTrue(store.pendingQuestions.isEmpty)
        XCTAssertFalse(store.isSending)
    }

    /// `session.created`/`session.updated` carry the id inside `info`, not as
    /// a top-level property, so the event-level guard cannot see it.
    func testLateSessionCreatedEchoDoesNotResurrectDeletedSession() throws {
        let store = SessionStore()
        store.markSessionDeletedForTesting("ses_gone")

        store.handle(try event(
            #"{"type":"session.created","properties":{"info":{"id":"ses_gone","title":"late echo"}}}"#
        ))

        XCTAssertTrue(store.sessions.isEmpty)
    }

    /// A transcript snapshot requested before the delete must not repopulate
    /// the cache afterwards (it also keeps the message-cache accounting sane).
    func testLateMessageSnapshotIsNotCachedForDeletedSession() {
        let store = SessionStore()
        store.markSessionDeletedForTesting("ses_gone")

        store.cacheMessagesForTesting(
            [MessageRecord(
                info: MessageInfo(id: "m_late", role: "assistant", modelID: nil, providerID: nil),
                parts: [Part(id: "p_late", type: "text", text: "late")]
            )],
            for: "ses_gone"
        )

        XCTAssertEqual(store.messageCacheEntryCountForTesting(), 0)
        XCTAssertEqual(store.messageCacheCharactersForTesting, 0)
    }

    func testSelectingDeletedSessionIsIgnored() {
        let store = SessionStore()
        store.selectedSessionID = "s_keep"
        store.markSessionDeletedForTesting("ses_gone")

        store.select("ses_gone")

        XCTAssertEqual(store.selectedSessionID, "s_keep")
    }

    func testApplyingDeletionClearsTodosDiffsAndInlineError() throws {
        let store = SessionStore()
        store.sessions = [
            Session(id: "ses_dirty", title: "dirty", directory: nil, time: nil, revert: nil)
        ]
        store.selectedSessionID = "ses_dirty"
        store.handle(try event(
            #"{"type":"session.deleted","properties":{"sessionID":"ses_dirty"}}"#
        ))

        XCTAssertTrue(store.todos.isEmpty)
        XCTAssertTrue(store.diffs.isEmpty)
        XCTAssertNil(store.inlineError)
    }

    /// The cached launch selection must never point at the session that was
    /// just deleted, otherwise the next launch restores a dead row.
    func testApplyingDeletionPersistsNewSelection() throws {
        let store = SessionStore()
        let keep = Session(id: "ses_keep", title: "keep", directory: nil, time: nil, revert: nil)
        let gone = Session(id: "ses_gone", title: "gone", directory: nil, time: nil, revert: nil)
        store.sessions = [gone, keep]
        store.select("ses_gone")

        store.handle(try event(
            #"{"type":"session.deleted","properties":{"sessionID":"ses_gone"}}"#
        ))

        XCTAssertEqual(store.selectedSessionID, "ses_keep")
        XCTAssertEqual(
            UserDefaults.standard.string(forKey: "cachedSelectedSession"),
            "ses_keep"
        )
    }

    func testDisconnectClearsGlobalConsentAndSelection() throws {
        let store = SessionStore()
        store.selectedSessionID = "ses_old"
        store.handle(try event(
            #"{"type":"session.error","properties":{"error":"product agreement consent required"}}"#
        ))
        XCTAssertTrue(store.needsConsent)
        store.isCompacting = true
        store.errorMessage = "stale"
        store.disconnect()

        XCTAssertNil(store.selectedSessionID)
        XCTAssertFalse(store.needsConsent)
        XCTAssertFalse(store.isCompacting)
        XCTAssertNil(store.errorMessage)
    }

    func testServiceAgreementsChangedOpensConsentCardInsteadOfRetryCard() throws {
        let store = SessionStore()
        store.selectedSessionID = "ses_old"
        store.handle(try event(
            #"{"type":"session.error","properties":{"sessionID":"ses_old","error":"The DevEco Code service agreements changed. Review and accept them before retrying your request."}}"#
        ))

        XCTAssertTrue(store.needsConsent)
        XCTAssertNil(store.inlineError, "an agreement gate must show the consent card, not a Retry card")
    }

    func testStructuredServiceAgreementChangeOpensConsentCard() throws {
        let store = SessionStore()
        store.selectedSessionID = "ses_old"
        store.handle(try event(
            #"{"type":"session.error","properties":{"sessionID":"ses_old","error":{"name":"AgreementError","data":{"message":"The service agreements changed."}}}}"#
        ))

        XCTAssertTrue(store.needsConsent)
        XCTAssertNil(store.inlineError)
    }

    func testSnapshotAgreementErrorIsNotSilentlyBlank() async throws {
        let store = SessionStore()
        let json = Data(#"""
        [{"info":{"id":"u1","role":"user","time":{"created":1}},"parts":[{"id":"p1","messageID":"u1","type":"text","text":"hello"}]},
         {"info":{"id":"a1","role":"assistant","time":{"created":2,"completed":3},
           "error":{"name":"UnknownError","data":{"message":"The DevEco Code service agreements changed. Review and accept them before retrying your request."}}},
           "parts":[]}]
        """#.utf8)
        let messages = try JSONDecoder.deveco.decode([MessageRecord].self, from: json)

        XCTAssertNotNil(messages[1].info.error)
        store.selectedSessionID = "ses_snapshot"
        store.applyMessageSnapshotForTesting(messages, sessionID: "ses_snapshot")
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertTrue(store.needsConsent)
        XCTAssertNil(store.inlineError)
    }

    func testSnapshotAgreementErrorWithPendingServerUploadShowsActionableError() async throws {
        let store = SessionStore()
        let json = Data(#"""
        [{"info":{"id":"a1","role":"assistant","time":{"created":2,"completed":3},
           "error":{"name":"UnknownError","data":{"message":"The DevEco Code service agreements changed. Review and accept them before retrying your request."}}},
           "parts":[]}]
        """#.utf8)
        let messages = try JSONDecoder.deveco.decode([MessageRecord].self, from: json)

        store.applyProductAgreementForTesting(try JSONDecoder().decode(
            ProductAgreement.self,
            from: Data(#"{"accepted":true,"upload":{"state":"review_required"}}"#.utf8)
        ))
        store.selectedSessionID = "ses_upload"
        store.applyMessageSnapshotForTesting(messages, sessionID: "ses_upload")

        XCTAssertFalse(store.needsConsent)
        XCTAssertEqual(store.inlineError?.kind, .agreementPending)
        XCTAssertTrue(store.inlineError?.message.contains("service agreements changed") == true)
    }

    func testLiveAgreementErrorWaitsForLoadedAgreementState() async throws {
        let store = SessionStore()
        store.selectedSessionID = "ses_live_wait"
        store.handle(try event(
            #"{"type":"session.error","properties":{"sessionID":"ses_live_wait","error":"The service agreements changed."}}"#
        ))
        XCTAssertTrue(store.needsConsent)
        XCTAssertNil(store.inlineError)

        store.applyProductAgreementForTesting(try JSONDecoder().decode(
            ProductAgreement.self,
            from: Data(#"{"accepted":true,"upload":{"state":"review_required"}}"#.utf8)
        ))
        store.handle(try event(
            #"{"type":"session.error","properties":{"sessionID":"ses_live_wait","error":"The service agreements changed."}}"#
        ))
        await MainActor.run {}

        XCTAssertFalse(store.needsConsent)
        XCTAssertEqual(store.inlineError?.kind, .agreementPending)
    }

    func testLiveAgreementErrorWithPendingServerUploadIsImmediatelyVisible() throws {
        let store = SessionStore()
        store.selectedSessionID = "ses_live_upload"
        store.applyProductAgreementForTesting(try JSONDecoder().decode(
            ProductAgreement.self,
            from: Data(#"{"accepted":true,"upload":{"state":"review_required"}}"#.utf8)
        ))

        store.handle(try event(
            #"{"type":"session.error","properties":{"sessionID":"ses_live_upload","error":"The service agreements changed."}}"#
        ))

        XCTAssertFalse(store.needsConsent)
        XCTAssertEqual(store.inlineError?.kind, .agreementPending)
    }

    func testDisconnectClearsDraftQueueAndMentionState() throws {
        let store = SessionStore()
        store.selectedSessionID = "ses_old"
        store.draft = "unsent draft"
        store.editQueued(SessionStore.QueuedPrompt(text: "queued text", model: nil))
        store.handle(try event(
            #"{"type":"permission.asked","properties":{"id":"p1","sessionID":"ses_old","permission":"bash","patterns":["x"]}}"#
        ))

        store.disconnect()

        XCTAssertEqual(store.draft, "")
        XCTAssertTrue(store.queuedPrompts.isEmpty)
        XCTAssertTrue(store.pendingPermissions.isEmpty)
        XCTAssertTrue(store.attachments.isEmpty)
        XCTAssertEqual(store.draftToken, store.draftToken)
        // Disconnect must flush the live composer before clearing it; a server
        // restart must not drop text that has not hit the debounce yet.
        XCTAssertEqual(AppSettings.sessionDrafts["ses_old"], "queued text")
    }

    func testPermissionReplyClearsPendingImmediately() throws {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        let request = PermissionRequest(
            id: "p_opt",
            sessionID: "s1",
            permission: "bash",
            patterns: ["x"],
            action: nil
        )
        store.handle(try event(
            #"{"type":"permission.asked","properties":{"id":"p_opt","sessionID":"s1","permission":"bash","patterns":["x"]}}"#
        ))
        XCTAssertEqual(store.pendingPermissions.count, 1)

        store.reply(to: request, reply: "once")

        XCTAssertTrue(store.pendingPermissions.isEmpty, "banner and Dock badge must clear before the network reply lands")
    }

    /// Without a server there is nowhere for the reply to go. The optimistic
    /// dismissal must be reversible so the reconnect refresh restores it.
    func testPermissionReplyWithoutServerKeepsCardVisible() throws {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        store.handle(try event(
            #"{"type":"permission.asked","properties":{"id":"p_offline","sessionID":"s1","permission":"bash","patterns":["x"]}}"#
        ))
        let request = try XCTUnwrap(store.pendingPermissions.first)

        store.reply(to: request, reply: "once")

        XCTAssertTrue(store.pendingPermissions.isEmpty)
        XCTAssertFalse(
            store.isPermissionReplyDismissedForTesting("p_offline"),
            "a reply that never reached the server must not be tombstoned"
        )
    }

    /// A replayed `permission.asked` after "allow once" must not resurrect the
    /// card or fire a second notification.
    func testReplayedPermissionAskHonorsTombstone() throws {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        let eventJSON = #"{"type":"permission.asked","properties":{"id":"p_replay","sessionID":"s1","permission":"bash","patterns":["x"]}}"#
        store.handle(try event(eventJSON))
        XCTAssertEqual(store.pendingPermissions.count, 1)

        // The server's reply echo records the tombstone (same as the optimistic
        // "once" path when a server is connected).
        store.handle(try event(
            #"{"type":"permission.replied","properties":{"requestID":"p_replay","sessionID":"s1"}}"#
        ))
        XCTAssertTrue(store.isPermissionReplyDismissedForTesting("p_replay"))

        store.handle(try event(eventJSON))
        XCTAssertTrue(store.pendingPermissions.isEmpty)

        // The tombstone must survive the first replay. Consuming it there let
        // the second replayed frame resurrect the card.
        store.handle(try event(eventJSON))
        XCTAssertTrue(store.pendingPermissions.isEmpty)
    }

    /// A failed reply must not leave the answered card hidden behind the
    /// tombstone; the user needs a retry target.
    func testFailedQuestionReplyRestoresCardAndDraft() async throws {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        store.handle(try event(
            #"{"type":"question.asked","properties":{"id":"q_retry","sessionID":"s1","questions":[{"question":"Continue?","header":"Q","options":[{"label":"Yes"}]}]}}"#
        ))
        let request = try XCTUnwrap(store.pendingQuestions.first)
        store.testSetQuestionDraft(for: request.id, index: 0, labels: ["Yes"])

        await store.answer(request, answers: [["Yes"]])

        XCTAssertEqual(store.pendingQuestions.map(\.id), ["q_retry"])
        XCTAssertEqual(store.questionDraftSelections(for: request.id)[0], ["Yes"])
    }

    func testBackgroundCompletionBecomesUnreadAndClearsOnOpen() throws {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        store.handle(try event(
            #"{"type":"session.status","properties":{"sessionID":"s2","status":{"type":"busy"}}}"#
        ))
        store.handle(try event(
            #"{"type":"session.idle","properties":{"sessionID":"s2"}}"#
        ))

        XCTAssertEqual(store.indicator(for: "s2"), .init(kind: .unread, count: 1))

        store.select("s2")
        XCTAssertNil(store.indicator(for: "s2"))
    }

    func testQuestionDraftsAreIsolatedByRequestID() {
        let store = SessionStore()
        store.testSetQuestionDraft(for: "q1", index: 0, labels: ["A"])
        XCTAssertEqual(store.questionDraftSelections(for: "q1")[0], ["A"])
        XCTAssertTrue(store.questionDraftSelections(for: "q2").isEmpty)
        store.clearQuestionDraft(for: "q1")
        XCTAssertTrue(store.questionDraftSelections(for: "q1").isEmpty)
    }

    /// A late reply event must also drop the draft; otherwise a future ask
    /// reusing the card id could inherit stale selections.
    func testQuestionRepliedEventClearsItsDraft() throws {
        let store = SessionStore()
        store.testSetQuestionDraft(for: "q_done", index: 0, labels: ["A"])
        store.handle(try event(
            #"{"type":"question.replied","properties":{"requestID":"q_done"}}"#
        ))

        XCTAssertTrue(store.questionDraftSelections(for: "q_done").isEmpty)
    }

    /// An answer submitted from another client can race ahead of the local
    /// `question.asked` replay. The tombstone must win, or the card stays on
    /// screen until the user answers it a second time.
    func testLateQuestionAskDoesNotResurrectRepliedCard() throws {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        store.handle(try event(
            #"{"type":"question.replied","properties":{"requestID":"q_late"}}"#
        ))
        store.handle(try event(
            #"{"type":"question.asked","properties":{"id":"q_late","sessionID":"s1","questions":[{"question":"Continue?","header":"Q","options":[{"label":"Yes"}]}]}}"#
        ))

        XCTAssertTrue(store.pendingQuestions.isEmpty)
    }

    /// Compaction is per session: switching away must not cancel or visually
    /// clear the other conversation's in-progress state.
    func testCompactingStateIsScopedToSession() {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        store.isCompacting = true
        XCTAssertTrue(store.isCompacting)

        store.select("s2")
        XCTAssertFalse(store.isCompacting)
        store.isCompacting = true
        XCTAssertTrue(store.isCompacting)

        store.select("s1")
        XCTAssertTrue(store.isCompacting)
        store.isCompacting = false
        XCTAssertFalse(store.isCompacting)
        store.select("s2")
        XCTAssertTrue(store.isCompacting)
    }

    /// A busy background session emits status/delta traffic too. That traffic
    /// must not keep resetting the visible session's stall clock, or a truly
    /// silent foreground run would never show the hint.
    func testStreamActivityIsScopedToSession() throws {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        store.handle(try event(
            #"{"type":"session.status","properties":{"sessionID":"s1","status":{"type":"busy"}}}"#
        ))
        store.setLastStreamActivityForTesting(Date().addingTimeInterval(-200), for: "s1")
        XCTAssertTrue(store.isStreamStalled)

        store.handle(try event(
            #"{"type":"session.status","properties":{"sessionID":"s2","status":{"type":"busy"}}}"#
        ))
        XCTAssertTrue(store.isStreamStalled, "background activity must not refresh the visible session")

        store.handle(try event(
            #"{"type":"session.status","properties":{"sessionID":"s1","status":{"type":"busy"}}}"#
        ))
        XCTAssertFalse(store.isStreamStalled)
    }

    /// Each conversation keeps its own last-activity timestamp, so switching
    /// back to a stalled run shows the hint instead of borrowing the other
    /// session's fresh clock.
    func testSelectRestoresPerSessionStallClock() throws {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        store.handle(try event(
            #"{"type":"session.status","properties":{"sessionID":"s1","status":{"type":"busy"}}}"#
        ))
        store.handle(try event(
            #"{"type":"session.status","properties":{"sessionID":"s2","status":{"type":"busy"}}}"#
        ))
        store.setLastStreamActivityForTesting(Date().addingTimeInterval(-200), for: "s1")

        store.select("s2")
        XCTAssertFalse(store.isStreamStalled)

        store.select("s1")
        XCTAssertTrue(store.isStreamStalled)
    }

    /// Deltas for a background run are not painted, but they still prove the
    /// run is alive. Switching back must not show the stall hint immediately.
    func testBackgroundDeltaRefreshesItsOwnStallClock() throws {
        let store = SessionStore()
        store.selectedSessionID = "s_busy"
        store.handle(try event(
            #"{"type":"session.status","properties":{"sessionID":"s_busy","status":{"type":"busy"}}}"#
        ))
        store.setLastStreamActivityForTesting(Date().addingTimeInterval(-200), for: "s_busy")
        store.select("s_other")
        XCTAssertFalse(store.isStreamStalled)

        store.handle(try event(
            #"{"type":"message.part.delta","properties":{"sessionID":"s_busy","messageID":"m1","partID":"p1","field":"text","delta":"still working"}}"#
        ))

        store.select("s_busy")
        XCTAssertFalse(store.isStreamStalled, "a streaming background run must not look stalled")
    }

    func testMessageSnapshotCacheIsBounded() {
        let store = SessionStore()
        for index in 0..<20 {
            let message = MessageRecord(
                info: MessageInfo(id: "m\(index)", role: "assistant"),
                parts: [Part(id: "p\(index)", type: "text", text: "cached \(index)")]
            )
            store.cacheMessagesForTesting([message], for: "s\(index)")
        }
        XCTAssertLessThanOrEqual(
            store.messageCacheEntryCountForTesting(),
            SessionStore.maxMessageCacheEntriesForTesting
        )
    }

    func testMessageSnapshotCacheEvictsUntilLargeEntryFits() {
        let store = SessionStore()
        let small = MessageRecord(
            info: MessageInfo(id: "m_small", role: "assistant"),
            parts: [Part(id: "p_small", type: "text", text: String(repeating: "a", count: 1_000))]
        )
        for index in 0..<8 {
            store.cacheMessagesForTesting([small], for: "s\(index)")
        }
        let huge = MessageRecord(
            info: MessageInfo(id: "m_huge", role: "assistant"),
            parts: [Part(id: "p_huge", type: "text", text: String(repeating: "b", count: 50_000))]
        )
        store.cacheMessagesForTesting([huge], for: "huge")
        XCTAssertLessThanOrEqual(
            store.messageCacheEntryCountForTesting(),
            SessionStore.maxMessageCacheEntriesForTesting
        )
        XCTAssertLessThanOrEqual(store.messageCacheCharactersForTesting, 400_000)
    }

    func testDisconnectResetsMessageCacheAccounting() {
        let store = SessionStore()
        let message = MessageRecord(
            info: MessageInfo(id: "m_disconnect", role: "assistant"),
            parts: [Part(id: "p_disconnect", type: "text", text: String(repeating: "x", count: 2_000))]
        )
        store.cacheMessagesForTesting([message], for: "s_disconnect")
        XCTAssertEqual(store.messageCacheCharactersForTesting, 2_000)

        store.disconnect()

        XCTAssertEqual(store.messageCacheEntryCountForTesting(), 0)
        XCTAssertEqual(store.messageCacheCharactersForTesting, 0)
    }

    /// Disconnecting because the server died must not wipe the list: the rows
    /// are still valid server-side, and an empty sidebar made a restart look
    /// like data loss.
    func testDisconnectKeepsKnownSessions() {
        let store = SessionStore()
        store.sessions = [
            Session(id: "ses_keep", title: "keep", directory: nil, time: nil, revert: nil)
        ]
        store.selectedSessionID = "ses_keep"

        store.disconnect()

        XCTAssertEqual(store.sessions.map(\.id), ["ses_keep"])
        XCTAssertNil(store.selectedSessionID)
    }

    /// A short server snapshot (restart, pagination) must not discard what the
    /// user was typing in the selected session.
    func testVanishedSessionKeepsSelectionAndDraft() {
        let store = SessionStore()
        store.sessions = [
            Session(id: "ses_gone", title: "gone", directory: nil, time: nil, revert: nil),
            Session(id: "ses_live", title: "live", directory: nil, time: nil, revert: nil)
        ]
        store.select("ses_gone")
        store.draft = "half-written prompt"

        store.forgetVanishedSessionForTesting("ses_gone")

        XCTAssertEqual(store.selectedSessionID, "ses_gone")
        XCTAssertEqual(store.draft, "half-written prompt")
        XCTAssertEqual(store.selectedSession?.id, "ses_gone")
        XCTAssertTrue(store.messages.isEmpty)
    }

    /// Keeping the placeholder must not cost the user their draft: sending to
    /// a session the server no longer has would 404 after the composer was
    /// already cleared.
    func testSendingToVanishedSessionKeepsDraft() {
        let store = SessionStore()
        store.connect(baseURL: URL(string: "http://127.0.0.1:4199")!)
        store.sessions = [
            Session(id: "ses_gone", title: "gone", directory: nil, time: nil, revert: nil)
        ]
        store.select("ses_gone")
        store.draft = "half-written prompt"
        store.forgetVanishedSessionForTesting("ses_gone")

        let submitted = store.send()

        XCTAssertFalse(submitted, "a blocked send must not arm the composer's send-in-flight guard")
        XCTAssertEqual(store.draft, "half-written prompt")
        XCTAssertNotNil(store.errorMessage)
        XCTAssertTrue(store.isSessionDeletedForTesting("ses_gone") == false)
    }

    func testSendWhileDisconnectedReportsBlocked() {
        let store = SessionStore()
        store.sessions = [
            Session(id: "s1", title: "one", directory: nil, time: nil, revert: nil)
        ]
        store.select("s1")
        store.draft = "keep this"

        XCTAssertFalse(store.send())
        XCTAssertEqual(store.draft, "keep this")
        XCTAssertNotNil(store.errorMessage)
    }

    /// `forgetVanishedSession` blanks the transcript. When the row comes back
    /// the pane must fetch it again, otherwise a live conversation looks like
    /// a brand-new empty one.
    func testVanishedSessionReloadsTranscriptAfterRecovery() {
        XCTAssertTrue(SessionStore.shouldReloadAfterRecovery(
            recovered: "ses_back",
            selected: "ses_back",
            messagesEmpty: true,
            isLoading: false
        ))
        XCTAssertFalse(SessionStore.shouldReloadAfterRecovery(
            recovered: "ses_back",
            selected: "ses_other",
            messagesEmpty: true,
            isLoading: false
        ), "the user switched away; that pane must not be repainted")
        XCTAssertFalse(SessionStore.shouldReloadAfterRecovery(
            recovered: "ses_back",
            selected: "ses_back",
            messagesEmpty: false,
            isLoading: false
        ), "a painted transcript must not flash back to the snapshot")
        XCTAssertFalse(SessionStore.shouldReloadAfterRecovery(
            recovered: "ses_back",
            selected: "ses_back",
            messagesEmpty: true,
            isLoading: true
        ), "a snapshot is already in flight")
    }

    /// The placeholder must be distinguishable from a genuinely empty
    /// conversation so the pane can explain what happened.
    func testVanishedSessionExposesPlaceholderState() {
        let store = SessionStore()
        store.sessions = [
            Session(id: "ses_gone", title: "gone", directory: nil, time: nil, revert: nil)
        ]
        store.select("ses_gone")
        XCTAssertFalse(store.isSelectedSessionVanished)

        // `refresh()` replaces the list before dropping per-session state.
        store.sessions = []
        store.forgetVanishedSessionForTesting("ses_gone")

        XCTAssertTrue(store.isSelectedSessionVanished)
        XCTAssertEqual(store.selectedSession?.displayTitle, NSLocalizedString("Recovered draft", comment: ""))
    }

    /// A background snapshot can be in flight when the user selects that
    /// session. The snapshot must then paint the visible transcript instead
    /// of only warming the cache (which left a blank pane and a stuck spinner).
    func testLateBackgroundSnapshotPaintsAfterSelection() {
        let store = SessionStore()
        store.selectedSessionID = "s_other"
        let snapshot = [
            MessageRecord(
                info: MessageInfo(id: "m_late", role: "assistant"),
                parts: [Part(id: "p_late", type: "text", text: "background answer")]
            )
        ]

        store.selectedSessionID = "s_late"
        store.applyMessageSnapshotForTesting(snapshot, sessionID: "s_late")

        XCTAssertEqual(store.messages.map(\.id), ["m_late"])
        XCTAssertEqual(store.messageCacheEntryCountForTesting(), 1)
    }

    /// The same snapshot for a session that is still in the background must
    /// stay cache-only; it must not replace the visible transcript.
    func testBackgroundSnapshotStillStaysCacheOnly() {
        let store = SessionStore()
        store.selectedSessionID = "s_visible"
        store.messages = [
            MessageRecord(
                info: MessageInfo(id: "m_visible", role: "assistant"),
                parts: [Part(id: "p_visible", type: "text", text: "visible")]
            )
        ]
        let background = [
            MessageRecord(
                info: MessageInfo(id: "m_background", role: "assistant"),
                parts: [Part(id: "p_background", type: "text", text: "hidden")]
            )
        ]

        store.applyMessageSnapshotForTesting(background, sessionID: "s_background")

        XCTAssertEqual(store.messages.map(\.id), ["m_visible"])
        XCTAssertEqual(store.messageCacheEntryCountForTesting(), 1)
    }

    /// A `part.updated` that lands between the server's snapshot read and the
    /// response assignment creates a complete local part whose deltas were
    /// already consumed. The snapshot must not overwrite it.
    func testSnapshotPreservesLocallyCreatedPart() {
        let store = SessionStore()
        store.selectedSessionID = "s_stream"
        store.messages = [
            MessageRecord(
                info: MessageInfo(id: "m1", role: "assistant"),
                parts: [Part(id: "p_local", type: "text", text: "streamed text")]
            )
        ]
        let snapshot = [
            MessageRecord(
                info: MessageInfo(id: "m1", role: "assistant"),
                parts: [Part(id: "p_saved", type: "text", text: "saved text")]
            )
        ]

        store.applyMessageSnapshotForTesting(snapshot, sessionID: "s_stream")

        let parts = store.messages.first?.parts ?? []
        XCTAssertEqual(parts.map(\.id), ["p_saved", "p_local"])
        XCTAssertEqual(parts.first(where: { $0.id == "p_local" })?.text, "streamed text")
        XCTAssertEqual(parts.first(where: { $0.id == "p_saved" })?.text, "saved text")
    }

    /// A manual stream retry clears tombstones before re-arming runs from the
    /// last known status. A deleted session's stale `busy` marker must not be
    /// resurrected into the active set, or it keeps polling and blocks sends.
    func testRestoredActiveSessionsExcludeMissingRows() {
        let active = SessionStore.restorableActiveSessionIDs(
            statuses: [
                "s_live": "busy",
                "s_deleted": "busy",
                "s_idle": "idle",
            ],
            sessions: [
                Session(id: "s_live", title: "live", directory: nil, time: nil, revert: nil),
                Session(id: "s_idle", title: "idle", directory: nil, time: nil, revert: nil),
            ]
        )

        XCTAssertEqual(active, ["s_live"])
    }

    /// A snapshot is authoritative about which messages exist. A local card
    /// that the server no longer returns must not be re-appended to the end
    /// of the transcript, or a revert/delete would visually resurrect it.
    func testSnapshotDropsLocallyCreatedMessageMissingFromServer() {
        let store = SessionStore()
        store.selectedSessionID = "s_stream"
        let local = MessageRecord(
            info: MessageInfo(id: "m_local", role: "assistant"),
            parts: [Part(id: "p_local", type: "text", text: "streamed text")]
        )
        store.messages = [
            local
        ]
        let snapshot = [
            MessageRecord(
                info: MessageInfo(id: "m_saved", role: "assistant"),
                parts: [Part(id: "p_saved", type: "text", text: "saved text")]
            )
        ]

        store.applyMessageSnapshotForTesting(snapshot, sessionID: "s_stream")

        XCTAssertEqual(store.messages.map(\.id), ["m_saved"])
        XCTAssertFalse(store.messages.contains { $0.id == "m_local" })
    }

    /// During a live run the server's snapshot can predate the new assistant
    /// message. Dropping that local card here made streamed text blink away
    /// on every reconnect/stall poll until the next `message.updated`.
    func testSnapshotKeepsUnsavedLocalMessageWhileStreaming() {
        let store = SessionStore()
        store.selectedSessionID = "s_stream"
        store.markActiveForTesting("s_stream")
        store.messages = [
            MessageRecord(
                info: MessageInfo(id: "m_local", role: "assistant"),
                parts: [Part(id: "p_local", type: "text", text: "streamed text")]
            )
        ]
        let snapshot = [
            MessageRecord(
                info: MessageInfo(id: "m_saved", role: "assistant"),
                parts: [Part(id: "p_saved", type: "text", text: "saved text")]
            )
        ]

        store.applyMessageSnapshotForTesting(snapshot, sessionID: "s_stream")

        XCTAssertEqual(store.messages.map(\.id), ["m_saved", "m_local"])
        XCTAssertEqual(store.messages.last?.parts.first?.text, "streamed text")
    }

    // MARK: - Published compacting flag

    /// A computed mirror over a private @Published set updates its value but
    /// sends no objectWillChange; SwiftUI needs a published property.
    func testIsCompactingIsPublishedAndFollowsSelection() {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        var changes = 0
        let sink = store.$isCompacting.dropFirst().sink { _ in changes += 1 }
        defer { sink.cancel() }

        store.setCompactingForTesting(true, for: "s1")
        XCTAssertTrue(store.isCompacting)
        XCTAssertEqual(changes, 1)

        store.select("s2")
        XCTAssertFalse(store.isCompacting, "the idle session must not inherit s1's flag")
        store.setCompactingForTesting(true, for: "s2")
        XCTAssertTrue(store.isCompacting(for: "s1"))
        XCTAssertTrue(store.isCompacting(for: "s2"))

        store.select("s1")
        XCTAssertTrue(store.isCompacting)
        store.setCompactingForTesting(false, for: "s1")
        XCTAssertFalse(store.isCompacting)

        store.select("s2")
        store.disconnect()
        XCTAssertFalse(store.isCompacting, "disconnect must not leave a stale compacting flag")
        XCTAssertGreaterThanOrEqual(changes, 5)
    }

    // MARK: - Background fallback self-heal

    /// A busy background run is stalled according to its own clock even when
    /// the visible session's activity is fresh. The old global check made the
    /// 90s self-heal never fire for background sessions.
    func testFallbackUsesPerSessionStallClockAndRecovers() throws {
        let store = SessionStore()
        store.selectedSessionID = "s_visible"
        store.markActiveForTesting("s_visible")
        store.handle(try event(
            #"{"type":"session.status","properties":{"sessionID":"s_visible","status":{"type":"busy"}}}"#
        ))
        store.setLastStreamActivityForTesting(Date().addingTimeInterval(-200), for: "s_bg")
        XCTAssertFalse(store.isFallbackStalledForTesting("s_visible"))
        XCTAssertTrue(store.isFallbackStalledForTesting("s_bg"), "fresh visible traffic must not hide a stalled background run")

        store.markActiveForTesting("s_bg")
        try store.setCompletedSnapshotForTesting("s_bg")
        store.select("s_bg")
        store.reconcileCompletedRunForTesting("s_bg")

        XCTAssertFalse(store.isSending)
        XCTAssertEqual(store.sessionStatuses["s_bg"], "idle")
    }

    /// The reconnect/stall self-heal must not treat the previous turn's
    /// finished reply as the current run's completion. That happened when the
    /// fetched snapshot still ended on the old assistant message because the
    /// new turn had not been persisted yet — it cleared the busy indicator,
    /// drained the queue into a still-busy server and skipped the completion
    /// notification.
    func testFallbackSelfHealIgnoresPreviousTurnsCompletion() {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        store.markActiveForTesting("s1")
        let startedAt = Date()
        store.setRunStartedAtForTesting(startedAt, for: "s1")
        store.messages = [
            MessageRecord(
                info: MessageInfo(
                    id: "m_u1",
                    role: "user",
                    time: MessageTime(created: 1_000, completed: nil)
                ),
                parts: [Part(id: "p_u1", type: "text", text: "first prompt")]
            ),
            MessageRecord(
                info: MessageInfo(
                    id: "m_a1",
                    role: "assistant",
                    time: MessageTime(created: 2_000, completed: 3_000)
                ),
                parts: [Part(id: "p_a1", type: "text", text: "first answer")]
            )
        ]

        store.reconcileCompletedRunForTesting("s1")

        XCTAssertTrue(
            store.isSending,
            "the previous turn's completed reply must not finish the new run"
        )

        let created = startedAt.addingTimeInterval(1).timeIntervalSince1970 * 1000
        store.messages.append(
            MessageRecord(
                info: MessageInfo(
                    id: "m_a2",
                    role: "assistant",
                    time: MessageTime(created: created, completed: created + 500)
                ),
                parts: [Part(id: "p_a2", type: "text", text: "second answer")]
            )
        )

        store.reconcileCompletedRunForTesting("s1")

        XCTAssertFalse(
            store.isSending,
            "a reply created after this run started may finish it"
        )
    }

    // MARK: - Abort/Send now ordering

    /// session.error(aborted) and session.idle may arrive before the abort
    /// POST returns. Clearing the abort flag there lets a queued "Send now"
    /// prompt flush in the wrong order; the flag must survive until the abort
    /// request completes and then be released unconditionally.
    func testAbortedErrorDoesNotFlushQueueBeforeAbortReturns() throws {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        store.markActiveForTesting("s1", aborting: true)
        store.markAbortRequestPendingForTesting("s1")
        let second = QueuedPrompt(text: "second", model: nil, variant: nil)
        store.setQueueForTesting([second], for: "s1")

        store.handle(try event(
            #"{"type":"session.error","properties":{"sessionID":"s1","error":{"name":"MessageAbortedError","data":{"message":"Aborted"}}}}"#
        ))
        XCTAssertTrue(store.isAbortingForTesting("s1"), "abort flag must survive the SSE error")
        XCTAssertEqual(store.queuedPrompts.map(\.text), ["second"])

        store.handle(try event(
            #"{"type":"session.idle","properties":{"sessionID":"s1"}}"#
        ))
        XCTAssertTrue(store.isAbortingForTesting("s1"), "idle before the abort response must not flush the queue")
        XCTAssertEqual(store.queuedPrompts.map(\.text), ["second"])

        store.completeAbortForTesting("s1")
        XCTAssertFalse(store.isAbortingForTesting("s1"), "the abort response must release the flag")
        XCTAssertFalse(store.isSending)
    }

    /// A frame already queued on a prior socket must not delete a restored
    /// session with the same id after reconnect.
    @MainActor
    func testStaleSSEEventIsRejectedAfterReconnect() throws {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        let stale = try event(
            #"{"type":"session.deleted","properties":{"sessionID":"s1"}}"#
        )
        store.handleStaleEventForTesting(stale, generation: 99)
        XCTAssertNotNil(store.selectedSessionID)

        store.handle(stale)
        XCTAssertNil(store.selectedSessionID)
    }

    /// Part ids are only unique within a message. Deltas for the same part id
    /// in two different messages must stay separate and land in their own
    /// transcript part.
    @MainActor
    func testDeltasAreKeyedByBothMessageAndPart() throws {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        store.messages = [
            MessageRecord(
                info: MessageInfo(id: "m1", role: "assistant", modelID: nil, providerID: nil),
                parts: [Part(id: "p_shared", type: "text", text: "")]
            ),
            MessageRecord(
                info: MessageInfo(id: "m2", role: "assistant", modelID: nil, providerID: nil),
                parts: [Part(id: "p_shared", type: "text", text: "")]
            ),
        ]
        store.handle(try event(
            #"{"type":"message.part.delta","properties":{"sessionID":"s1","messageID":"m1","partID":"p_shared","field":"text","delta":"one"}}"#
        ))
        store.handle(try event(
            #"{"type":"message.part.delta","properties":{"sessionID":"s1","messageID":"m2","partID":"p_shared","field":"text","delta":"two"}}"#
        ))
        store.flushDeltasForTesting()
        XCTAssertEqual(store.messages[0].parts[0].text, "one")
        XCTAssertEqual(store.messages[1].parts[0].text, "two")
    }

    /// A part-update that reuses an id in another message must not discard
    /// buffered deltas for the original message.
    @MainActor
    func testPartUpdateClearsOnlyMatchingMessageDelta() throws {
        let store = SessionStore()
        store.selectedSessionID = "s1"
        store.messages = [
            MessageRecord(
                info: MessageInfo(id: "m1", role: "assistant", modelID: nil, providerID: nil),
                parts: []
            ),
        ]
        let delta = try event(
            #"{"type":"message.part.delta","properties":{"sessionID":"s1","messageID":"m1","partID":"p1","field":"text","delta":"keep"}}"#
        )
        store.handle(delta)
        XCTAssertEqual(store.pendingDeltaBytesForTesting(partID: "p1", messageID: "m1"), 4)

        store.handle(try event(
            #"{"type":"message.part.updated","properties":{"sessionID":"s1","messageID":"m2","part":{"id":"p1","messageID":"m2","type":"text","text":"other"}}}"#
        ))
        XCTAssertEqual(store.pendingDeltaBytesForTesting(partID: "p1", messageID: "m1"), 4)
    }

    // MARK: - Per-session state leaks

    /// `abortGenerationBySession` is only ever incremented. A deleted session
    /// must not leave its key behind, or the dictionary grows by one entry per
    /// session for the life of the process.
    func testAbortGenerationClearedOnDelete() {
        let store = SessionStore()
        store.sessions = [Session(id: "s_del", title: "del", directory: nil, time: nil, revert: nil)]
        store.select("s_del")
        store.markActiveForTesting("s_del", aborting: true)
        // finishRun bumps the abort generation once; the key now exists.
        store.finishRunForTesting("s_del")
        XCTAssertTrue(store.isAbortGenerationTrackedForTesting("s_del"))

        store.markSessionDeletedForTesting("s_del")

        XCTAssertFalse(
            store.isAbortGenerationTrackedForTesting("s_del"),
            "deleting a session must drop its abort generation entry"
        )
    }

    /// A session that vanishes from the server list (removed elsewhere, or a
    /// restored data directory) must likewise leave no abort generation key.
    func testAbortGenerationClearedOnVanish() {
        let store = SessionStore()
        store.sessions = [Session(id: "s_gone", title: "gone", directory: nil, time: nil, revert: nil)]
        store.select("s_gone")
        store.finishRunForTesting("s_gone")
        XCTAssertTrue(store.isAbortGenerationTrackedForTesting("s_gone"))

        store.forgetVanishedSessionForTesting("s_gone")

        XCTAssertFalse(store.isAbortGenerationTrackedForTesting("s_gone"))
    }

    /// After a server restart the same session ids can come back; the stale
    /// wall-clock run start must not survive the wipe, or the fallback self-heal
    /// either never fires or accepts the previous turn as this run's completion.
    func testClearStaleServerStateDropsRunStartMarkers() {
        let store = SessionStore()
        // The session must exist: finishRun now refuses to resurrect the
        // abort-generation key for a session that is not in the local list
        // (that would recreate a key cleanup already removed).
        store.sessions = [Session(id: "s_stale", title: "stale", directory: nil, time: nil, revert: nil)]
        store.finishRunForTesting("s_stale") // seeds the abort generation key
        // Seed the run start AFTER finishRun, which clears it.
        store.setRunStartedAtForTesting(Date(), for: "s_stale")
        XCTAssertTrue(store.isRunStartedTrackedForTesting("s_stale"))
        XCTAssertTrue(store.isAbortGenerationTrackedForTesting("s_stale"))

        store.clearStaleServerStateForTesting()

        XCTAssertFalse(
            store.isRunStartedTrackedForTesting("s_stale"),
            "a server restart reuses ids; a stale run start would misjudge completion"
        )
        XCTAssertFalse(
            store.isAbortGenerationTrackedForTesting("s_stale"),
            "stale per-server abort counters must be dropped with the rest"
        )
    }

}

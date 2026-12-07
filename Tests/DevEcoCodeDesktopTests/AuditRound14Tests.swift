import XCTest
@testable import DevEcoCodeDesktop

/// Covers the fourteenth audit round: follow-scroll now keys off the existing
/// `transcriptRevision` instead of a second published `streamTick` counter.
@MainActor
final class AuditRound14Tests: XCTestCase {

    private func part(_ json: String) throws -> Part {
        try JSONDecoder.deveco.decode(Part.self, from: Data(json.utf8))
    }

    private func event(_ json: String) throws -> DevEvent {
        try JSONDecoder.deveco.decode(DevEvent.self, from: Data(json.utf8))
    }

    func testInPlaceDeltaAdvancesTranscriptRevision() throws {
        let store = SessionStore()
        store.sessions = [
            Session(id: "s1", title: "one", directory: nil, time: nil, revert: nil)
        ]
        store.selectedSessionID = "s1"
        store.messages = [
            MessageRecord(
                info: MessageInfo(id: "m1", role: "assistant", modelID: nil, providerID: nil),
                parts: [try part(#"{"id":"p1","type":"text","text":""}"#)]
            )
        ]
        let before = store.transcriptRevision

        store.appendForTesting("hello", partID: "p1", messageID: "m1")
        store.flushDeltasForTesting()

        XCTAssertGreaterThan(
            store.transcriptRevision,
            before,
            "in-place streaming text must still invalidate the transcript"
        )
        XCTAssertEqual(store.messages[0].parts[0].text, "hello")
    }

    func testAppendingMessageAdvancesTranscriptRevision() throws {
        let store = SessionStore()
        store.sessions = [
            Session(id: "s1", title: "one", directory: nil, time: nil, revert: nil)
        ]
        store.selectedSessionID = "s1"
        let before = store.transcriptRevision

        let event = try JSONDecoder.deveco.decode(
            DevEvent.self,
            from: Data(#"{"type":"message.updated","properties":{"sessionID":"s1","info":{"id":"m1","role":"assistant"}}}"#.utf8)
        )
        store.handle(event)

        XCTAssertGreaterThan(store.transcriptRevision, before)
        XCTAssertEqual(store.messages.map(\.id), ["m1"])
    }

    /// Stop clears pending questions; a later refresh/replay must not put the
    /// card back. The permission branch already recorded a tombstone — the
    /// question branch did not.
    func testAbortDismissesPendingQuestionsSoReplayCannotResurrectThem() async throws {
        let store = SessionStore()
        store.sessions = [
            Session(id: "s1", title: "one", directory: nil, time: nil, revert: nil)
        ]
        store.selectedSessionID = "s1"
        let ask = try event(
            #"{"type":"question.asked","properties":{"id":"q1","sessionID":"s1","questions":[{"question":"Continue?","header":"Q","options":[{"label":"Yes"}]}]}}"#
        )
        store.handle(ask)
        XCTAssertEqual(store.pendingQuestions.map(\.id), ["q1"])

        store.abort()
        for _ in 0..<50 where !store.pendingQuestions.isEmpty {
            await Task.yield()
        }
        XCTAssertTrue(store.pendingQuestions.isEmpty)

        store.handle(ask)
        XCTAssertTrue(
            store.pendingQuestions.isEmpty,
            "a question belonging to a stopped run must not reappear on replay"
        )
    }

    /// A 404 used to always render "Model unavailable — pick another model",
    /// even when the missing thing was the conversation or a permission.
    func testNotFoundClassificationDistinguishesSessionFromModel() {
        XCTAssertEqual(
            FailureKind.classify("Session not found", statusCode: 404),
            .notFound
        )
        XCTAssertEqual(
            FailureKind.classify(#"{"message":"Permission not found"}"#, statusCode: 404),
            .notFound
        )
        XCTAssertEqual(
            FailureKind.classify(#"{"message":"Session ses_model not found"}"#, statusCode: 404),
            .notFound,
            "a session id containing 'model' must not become a model error"
        )
        XCTAssertEqual(
            FailureKind.classify("Model not found", statusCode: 404),
            .modelUnavailable
        )
        XCTAssertEqual(
            FailureKind.classify("provider not configured", statusCode: 404),
            .modelUnavailable
        )
    }
}

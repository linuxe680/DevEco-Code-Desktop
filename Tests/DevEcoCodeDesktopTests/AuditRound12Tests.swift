import XCTest
@testable import DevEcoCodeDesktop

/// Covers the twelfth audit round's network timeout policy.
@MainActor
final class AuditRound12Tests: XCTestCase {

    private func event(_ json: String) throws -> DevEvent {
        try JSONDecoder.deveco.decode(DevEvent.self, from: Data(json.utf8))
    }

    func testCompactAndSummarizeUseLongRunningTimeout() {
        XCTAssertEqual(
            APIClient.timeout(forPath: "session/s1/compact"),
            APIClient.longRunningTimeout
        )
        XCTAssertEqual(
            APIClient.timeout(forPath: "session/s1/summarize"),
            APIClient.longRunningTimeout
        )
    }

    func testOrdinaryEndpointsKeepInteractiveTimeout() {
        XCTAssertEqual(
            APIClient.timeout(forPath: "session/s1/message"),
            APIClient.defaultTimeout
        )
        XCTAssertEqual(
            APIClient.timeout(forPath: "session/s1/abort"),
            APIClient.defaultTimeout
        )
        XCTAssertEqual(
            APIClient.timeout(forPath: ""),
            APIClient.defaultTimeout
        )
    }

    /// A session that vanished from the server list can no longer answer a
    /// permission/question request; leaving the card visible only produces a
    /// 404. The user's question selections are kept in case the row returns.
    func testVanishedSessionDropsPendingCardsButKeepsQuestionDraft() throws {
        let store = SessionStore()
        store.sessions = [
            Session(id: "s1", title: "one", directory: nil, time: nil, revert: nil)
        ]
        store.selectedSessionID = "s1"
        store.handle(try event(
            #"{"type":"permission.asked","properties":{"id":"p1","sessionID":"s1","permission":"bash","patterns":["x"]}}"#
        ))
        store.handle(try event(
            #"{"type":"question.asked","properties":{"id":"q1","sessionID":"s1","questions":[{"question":"Continue?","header":"Q","options":[{"label":"Yes"}]}]}}"#
        ))
        let question = try XCTUnwrap(store.pendingQuestions.first)
        store.testSetQuestionDraft(for: question.id, index: 0, labels: ["Yes"])

        store.forgetVanishedSessionForTesting("s1")

        XCTAssertTrue(store.pendingPermissions.isEmpty)
        XCTAssertTrue(store.pendingQuestions.isEmpty)
        XCTAssertEqual(store.questionDraftSelections(for: question.id)[0], ["Yes"])
        XCTAssertTrue(store.isSelectedSessionVanished)
    }
}

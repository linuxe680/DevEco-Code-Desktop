import XCTest
@testable import DevEcoCodeDesktop

/// The `question` card's payload shape. Single choice takes exactly one answer:
/// a typed custom answer replaces the picked option. Sending both made the
/// server choose, and the loser vanished without a trace.
final class QuestionAnswerTests: XCTestCase {

    private func question(multiple: Bool? = nil, custom: Bool? = true) -> UserQuestionInfo {
        UserQuestionInfo(
            question: "Which one?",
            header: "Pick",
            options: [
                UserQuestionOption(label: "A", description: nil),
                UserQuestionOption(label: "B", description: nil),
            ],
            multiple: multiple,
            details: nil,
            custom: custom
        )
    }

    func testSingleChoiceOptionOnly() {
        var draft = QuestionDraft()
        draft.selections[0] = ["A"]
        XCTAssertEqual(
            QuestionCardState.answers(for: [question()], draft: draft),
            [["A"]]
        )
    }

    func testSingleChoiceCustomOnly() {
        var draft = QuestionDraft()
        draft.customAnswers[0] = "neither"
        XCTAssertEqual(
            QuestionCardState.answers(for: [question()], draft: draft),
            [["neither"]]
        )
    }

    func testSingleChoiceCustomReplacesPickedOption() {
        var draft = QuestionDraft()
        draft.selections[0] = ["A"]
        draft.customAnswers[0] = "neither"
        // The regression: this used to return [["A", "neither"]].
        XCTAssertEqual(
            QuestionCardState.answers(for: [question()], draft: draft),
            [["neither"]]
        )
    }

    func testMultiChoiceKeepsOptionAndCustom() {
        var draft = QuestionDraft()
        draft.selections[0] = ["A", "B"]
        draft.customAnswers[0] = "also C"
        XCTAssertEqual(
            QuestionCardState.answers(for: [question(multiple: true)], draft: draft),
            [["A", "B", "also C"]]
        )
    }

    func testQuestionDecodesProtocolMultiSelectAliases() throws {
        for field in ["multiSelect", "multi_select", "multiple"] {
            let json = """
            {"question":"Pick","header":"Choice","options":[{"label":"A"}],"\(field)":true}
            """
            let decoded = try JSONDecoder.deveco.decode(UserQuestionInfo.self, from: Data(json.utf8))
            XCTAssertTrue(decoded.allowsMultipleSelection, "missing \(field)")
        }

        let maxSelections = """
        {"question":"Pick","header":"Choice","options":[{"label":"A"}],"maxSelections":2}
        """
        let decoded = try JSONDecoder.deveco.decode(UserQuestionInfo.self, from: Data(maxSelections.utf8))
        XCTAssertTrue(decoded.allowsMultipleSelection)
    }

    func testMultiSelectPayloadDoesNotCollapseToSingleChoice() throws {
        let json = """
        {"question":"Pick","header":"Choice","options":[{"label":"A"},{"label":"B"}],"multiSelect":true}
        """
        let question = try JSONDecoder.deveco.decode(UserQuestionInfo.self, from: Data(json.utf8))
        let draft = QuestionDraft()
        draft.selections[0] = ["A", "B"]
        XCTAssertEqual(
            QuestionCardState.answers(for: [question], draft: draft),
            [["A", "B"]]
        )
    }

    func testMissingMultiSelectFlagIsInferredFromPrompt() throws {
        let json = """
        {"question":"右键菜单需要哪些能力？（可多选）","header":"右键菜单需要哪些能力？（可多选）","options":[{"label":"A"}]}
        """
        let question = try JSONDecoder.deveco.decode(UserQuestionInfo.self, from: Data(json.utf8))
        XCTAssertNil(question.multiple)
        XCTAssertTrue(question.allowsMultipleSelection)

        let explicitSingle = UserQuestionInfo(
            question: "Pick one (multiple choices mentioned)",
            header: "Choice",
            options: [],
            multiple: false,
            details: nil,
            custom: nil
        )
        XCTAssertFalse(explicitSingle.allowsMultipleSelection)
    }

    func testWhitespaceOnlyCustomIsIgnored() {
        var draft = QuestionDraft()
        draft.selections[0] = ["A"]
        draft.customAnswers[0] = "   \n  "
        XCTAssertEqual(
            QuestionCardState.answers(for: [question()], draft: draft),
            [["A"]]
        )
    }

    func testCustomIsTrimmed() {
        var draft = QuestionDraft()
        draft.customAnswers[0] = "  spaced  "
        XCTAssertEqual(
            QuestionCardState.answers(for: [question()], draft: draft),
            [["spaced"]]
        )
    }

    func testQuestionsAreAnsweredIndependently() {
        let first = UserQuestionInfo(
            question: "First?", header: "One", options: [],
            multiple: nil, details: nil, custom: true
        )
        let second = UserQuestionInfo(
            question: "Second?", header: "Two", options: [],
            multiple: true, details: nil, custom: true
        )
        var draft = QuestionDraft()
        draft.selections[0] = ["A"]
        draft.customAnswers[1] = "x"
        draft.selections[1] = ["B"]

        XCTAssertEqual(
            QuestionCardState.answers(for: [first, second], draft: draft),
            [["A"], ["B", "x"]]
        )
    }

    func testEmptyDraftProducesEmptyArrayPerQuestion() {
        XCTAssertEqual(
            QuestionCardState.answers(for: [question()], draft: QuestionDraft()),
            [[]]
        )
    }

    func testNoQuestionsProducesNoAnswers() {
        XCTAssertEqual(QuestionCardState.answers(for: [], draft: QuestionDraft()), [])
    }

    // MARK: - Overview rail density

    func testOverviewTicksAreCapped() {
        // 3,000 messages used to build 3,000 Capsules per scroll update.
        XCTAssertEqual(TranscriptOverview.tickCount(for: 3_000), TranscriptOverview.maxTicks)
        XCTAssertEqual(TranscriptOverview.tickCount(for: 10), 10)
        XCTAssertEqual(TranscriptOverview.tickCount(for: 0), 0)
        XCTAssertEqual(TranscriptOverview.tickCount(for: -5), 0)
    }
}

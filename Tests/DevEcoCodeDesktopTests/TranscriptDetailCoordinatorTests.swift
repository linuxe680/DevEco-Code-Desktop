import XCTest
@testable import DevEcoCodeDesktop

final class TranscriptDetailCoordinatorTests: XCTestCase {
    private func presentation(
        id: String,
        text: String? = nil,
        parts: [Part] = []
    ) -> TranscriptDetailCoordinator.Presentation {
        TranscriptDetailCoordinator.Presentation(
            id: id,
            title: id,
            thinkingText: text,
            toolParts: parts,
            toolContext: ToolCardContext()
        )
    }

    func testTranscriptGroupingKeepsReasoningVisibleAtTheAnchor() throws {
        let json = Data(#"{"info":{"id":"m1","role":"assistant","time":{"created":1}},"parts":[{"id":"p1","messageID":"m1","type":"reasoning","text":"working"}]}"#.utf8)
        let message = try JSONDecoder.deveco.decode(MessageRecord.self, from: json)
        let rows = TranscriptRowCache().rows(for: [message], revision: 1)

        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].thinking?.anchorID, "m1")
        XCTAssertEqual(rows[0].thinking?.text, "working")
    }

    func testTogglingSamePanelClosesIt() {
        let coordinator = TranscriptDetailCoordinator()
        let panel = presentation(id: "thinking", text: "reasoning")

        coordinator.toggle(panel)
        XCTAssertEqual(coordinator.presentation?.id, "thinking")
        XCTAssertEqual(coordinator.presentation?.thinkingText, "reasoning")

        coordinator.toggle(panel)
        XCTAssertNil(coordinator.presentation)
    }

    func testSwitchingPanelsKeepsOnlyOnePresentation() throws {
        let coordinator = TranscriptDetailCoordinator()
        let json = Data(#"{"id":"tool-1","type":"tool","tool":"bash"}"#.utf8)
        let part = try JSONDecoder.deveco.decode(Part.self, from: json)

        coordinator.toggle(presentation(id: "thinking", text: "reasoning"))
        coordinator.toggle(presentation(id: "tools", parts: [part]))

        XCTAssertEqual(coordinator.presentation?.id, "tools")
        XCTAssertEqual(coordinator.presentation?.toolParts.count, 1)
        XCTAssertNil(coordinator.presentation?.thinkingText)
    }

    func testDismissClearsActivePanel() {
        let coordinator = TranscriptDetailCoordinator()
        coordinator.toggle(presentation(id: "thinking", text: "reasoning"))

        coordinator.dismiss()

        XCTAssertNil(coordinator.presentation)
    }

    func testStreamingThinkingRefreshesOpenPanel() {
        let coordinator = TranscriptDetailCoordinator()
        coordinator.toggle(presentation(id: "thinking", text: "first"))

        coordinator.updateThinking(id: "thinking", text: "first\nsecond")

        XCTAssertEqual(coordinator.presentation?.thinkingText, "first\nsecond")
    }
}

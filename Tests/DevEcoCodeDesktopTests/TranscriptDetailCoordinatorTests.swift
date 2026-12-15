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

    func testTogglingSamePanelClosesIt() {
        let coordinator = TranscriptDetailCoordinator()
        let panel = presentation(id: "thinking")

        coordinator.toggle(panel)
        XCTAssertEqual(coordinator.presentation?.id, "thinking")

        coordinator.toggle(panel)
        XCTAssertNil(coordinator.presentation)
    }

    func testSwitchingPanelsKeepsOnlyOnePresentation() {
        let coordinator = TranscriptDetailCoordinator()

        coordinator.toggle(presentation(id: "thinking"))
        coordinator.toggle(presentation(
            id: "tools",
            parts: [Part(type: "tool", tool: "bash")]
        ))

        XCTAssertEqual(coordinator.presentation?.id, "tools")
        XCTAssertTrue(coordinator.isPresenting("tools"))
        XCTAssertFalse(coordinator.isPresenting("thinking"))
    }

    func testDismissClearsTheActivePanel() {
        let coordinator = TranscriptDetailCoordinator()
        coordinator.toggle(presentation(id: "thinking", text: "reasoning"))

        coordinator.dismiss()

        XCTAssertNil(coordinator.presentation)
        XCTAssertFalse(coordinator.isPresenting("thinking"))
    }

    func testStreamingThinkingRefreshesTheOpenPanel() {
        let coordinator = TranscriptDetailCoordinator()
        coordinator.toggle(presentation(id: "thinking", text: "first"))

        coordinator.updateThinking(id: "thinking", text: "first\nsecond")

        XCTAssertEqual(coordinator.presentation?.thinkingText, "first\nsecond")
    }

    func testRunningToolPartsRefreshTheOpenPanel() {
        let coordinator = TranscriptDetailCoordinator()
        coordinator.toggle(presentation(id: "tools"))
        let running = Part(
            id: "tool-1",
            type: "tool",
            tool: "bash",
            state: ToolState(status: "running", title: "Build")
        )

        coordinator.updateTools(
            id: "tools",
            title: "Execution · 1 step",
            parts: [running],
            context: ToolCardContext()
        )

        XCTAssertEqual(coordinator.presentation?.title, "Execution · 1 step")
        XCTAssertEqual(coordinator.presentation?.toolParts.first?.state?.status, "running")
    }

    func testUpdatesForAnotherPanelDoNotReplaceTheActiveOne() {
        let coordinator = TranscriptDetailCoordinator()
        coordinator.toggle(presentation(id: "tools"))

        coordinator.updateThinking(id: "thinking", text: "ignored")

        XCTAssertEqual(coordinator.presentation?.id, "tools")
        XCTAssertNil(coordinator.presentation?.thinkingText)
    }
}

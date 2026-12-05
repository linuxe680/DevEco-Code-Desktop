import XCTest
@testable import DevEcoCodeDesktop

/// Tool output is raw text. Sending it through the Markdown prose parser
/// silently rewrote it — `# comment` became a heading, `- old line` a bullet,
/// `---` a divider. These tests pin the routing that keeps terminal text and
/// diffs intact, and the slicing that keeps a huge log from freezing layout.
final class ToolOutputTests: XCTestCase {

    // MARK: - Diff detection

    func testHunkHeaderIsADiff() {
        let patch = """
        @@ -1,4 +1,5 @@
         context
        -old
        +new
        """
        XCTAssertTrue(ToolOutputClassifier.looksLikeDiff(patch))
    }

    func testGitPreambleIsADiff() {
        XCTAssertTrue(ToolOutputClassifier.looksLikeDiff("diff --git a/A.swift b/A.swift"))
    }

    func testFileHeaderPairIsADiff() {
        let patch = """
        --- a/A.swift
        +++ b/A.swift
        @@ -1 +1 @@
        -a
        +b
        """
        XCTAssertTrue(ToolOutputClassifier.looksLikeDiff(patch))
    }

    func testProseWithBulletsIsNotADiff() {
        let text = """
        Here is what changed:
        - the parser
        - the renderer
        """
        XCTAssertFalse(ToolOutputClassifier.looksLikeDiff(text))
    }

    func testHorizontalRuleIsNotADiff() {
        // A lone `---` is a Markdown divider, not a file header: without a
        // matching `+++` line there is nothing to colorize.
        XCTAssertFalse(ToolOutputClassifier.looksLikeDiff("intro\n\n---\n\nbody"))
    }

    // MARK: - Tool routing

    func testTerminalToolsRenderRaw() {
        for tool in ["bash", "shell", "read", "grep", "glob", "edit", "write", "patch"] {
            XCTAssertTrue(ToolOutputClassifier.prefersRaw(tool), "\(tool) should render raw")
        }
    }

    func testProseToolsKeepMarkdown() {
        for tool in ["webfetch", "websearch", "memory-read", "todo-write",
                     "read-image", "task", "question", "skill"] {
            XCTAssertFalse(ToolOutputClassifier.prefersRaw(tool), "\(tool) should stay Markdown")
        }
    }

    func testPrefixedVariantsRenderRaw() {
        XCTAssertTrue(ToolOutputClassifier.prefersRaw("fs-read"))
        XCTAssertTrue(ToolOutputClassifier.prefersRaw("code_edit"))
    }

    func testUnknownAndMissingToolsKeepMarkdown() {
        XCTAssertFalse(ToolOutputClassifier.prefersRaw(nil))
        XCTAssertFalse(ToolOutputClassifier.prefersRaw(""))
        XCTAssertFalse(ToolOutputClassifier.prefersRaw("some-custom-tool"))
    }

    func testReadOutputWithCommentIsRawNotMarkdown() {
        // The exact regression: a Python file whose first line is a comment
        // used to render as an H1 heading.
        let source = """
        # Parse the config
        def load(path):
            return path
        """
        XCTAssertEqual(
            ToolOutputClassifier.kind(for: source, tool: "read"),
            .raw
        )
    }

    func testBashGitDiffIsDiff() {
        let output = """
        diff --git a/A.swift b/A.swift
        index 111..222 100644
        --- a/A.swift
        +++ b/A.swift
        @@ -1 +1 @@
        -let a = 1
        +let a = 2
        """
        XCTAssertEqual(ToolOutputClassifier.kind(for: output, tool: "bash"), .diff)
    }

    func testWebFetchOutputStaysMarkdown() {
        let markdown = "# Title\n\n- one\n- two"
        XCTAssertEqual(ToolOutputClassifier.kind(for: markdown, tool: "webfetch"), .markdown)
    }

    // MARK: - Slicing

    func testShortOutputIsNotSliced() {
        let text = "a\nb\nc"
        let slice = ToolOutputView.slice(text, limit: 400)
        XCTAssertEqual(slice.text, text)
        XCTAssertEqual(slice.hiddenLines, 0)
        XCTAssertEqual(slice.longestLine, 1)
    }

    func testLongOutputIsSlicedAndCounted() {
        let text = (1...1_000).map { "line \($0)" }.joined(separator: "\n")
        let slice = ToolOutputView.slice(text, limit: 400)
        XCTAssertEqual(slice.hiddenLines, 600)
        XCTAssertTrue(slice.text.hasPrefix("line 1\n"))
        XCTAssertTrue(slice.text.hasSuffix("line 400"))
        XCTAssertFalse(slice.text.contains("line 401"))
    }

    func testSliceKeepsBlankLinesInsideTheVisiblePart() {
        let text = "a\n\nb\n\nc"
        let slice = ToolOutputView.slice(text, limit: 400)
        XCTAssertEqual(slice.text, text)
    }

    func testLongestLineIsMeasuredInBytes() {
        // A single wide line drives the wrap decision; CJK text is 3 bytes per
        // character in UTF-8 and therefore trips the threshold sooner.
        let text = "短\n" + String(repeating: "字", count: 10)
        let slice = ToolOutputView.slice(text, limit: 400)
        XCTAssertEqual(slice.longestLine, 30)
    }

    func testSliceAtExactLimitKeepsEverything() {
        let text = "a\nb\nc"
        let slice = ToolOutputView.slice(text, limit: 3)
        XCTAssertEqual(slice.text, text)
        XCTAssertEqual(slice.hiddenLines, 0)
    }

    func testZeroLimitDoesNotCrash() {
        let slice = ToolOutputView.slice("a\nb", limit: 0)
        XCTAssertEqual(slice.text, "a\nb")
        XCTAssertEqual(slice.hiddenLines, 0)
    }
}

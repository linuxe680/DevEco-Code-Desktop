import XCTest
import AppKit
import SwiftUI
@testable import DevEcoCodeDesktop

/// Regressions for the defects found during the code audit. Each test pins the
/// exact behaviour that was wrong before, so a future refactor cannot quietly
/// reintroduce it.
@MainActor
final class AuditFixTests: XCTestCase {

    // MARK: - Markdown export

    /// The escape backslash used to be placed by counting
    /// `count - trimmed.count`, which folded *trailing* whitespace into the
    /// indent and pushed the backslash past the list marker.
    ///
    /// The line has to be an interior one: the exporter trims the leading and
    /// trailing whitespace of the whole message before escaping, so only inner
    /// lines keep their indentation.
    func testExportEscapesIndentedListItemWithTrailingWhitespace() {
        let session = Session(id: "s_audit_1", title: "T", directory: nil, time: nil, revert: nil)
        let messages = [
            MessageRecord(
                info: MessageInfo(id: "m1", role: "user"),
                parts: [Part(id: "p1", type: "text", text: "intro\n  - item  \nend")]
            ),
        ]

        let markdown = TranscriptExporter.markdown(session: session, messages: messages)

        XCTAssertTrue(markdown.contains("  \\- item"), "expected the indent to be preserved verbatim:\n\(markdown)")
        XCTAssertFalse(markdown.contains("  - \\- item"), "the backslash must not land after the marker:\n\(markdown)")
    }

    func testExportKeepsListEscapeWithoutTrailingWhitespace() {
        let session = Session(id: "s_audit_2", title: "T", directory: nil, time: nil, revert: nil)
        let messages = [
            MessageRecord(
                info: MessageInfo(id: "m1", role: "user"),
                parts: [Part(id: "p1", type: "text", text: "- item")]
            ),
        ]

        let markdown = TranscriptExporter.markdown(session: session, messages: messages)
        XCTAssertTrue(markdown.contains("\\- item"), markdown)
    }

    // MARK: - Attachment image cache

    func testImageCacheKeyIsStableAndCompact() {
        let url = "data:image/png;base64," + String(repeating: "A", count: 400_000)
        let first = ImageCache.cacheKey(for: url)
        let second = ImageCache.cacheKey(for: url)

        XCTAssertEqual(first, second, "the same URL must always map to the same key")
        // A multi-hundred-KB data URL must not be retained as the key itself.
        XCTAssertLessThan((first as String).count, 40)
    }

    func testImageCacheKeyDistinguishesDifferentURLs() {
        let a = ImageCache.cacheKey(for: "data:image/png;base64,AAAA")
        let b = ImageCache.cacheKey(for: "data:image/png;base64,AAAB")
        XCTAssertNotEqual(a, b)
    }

    /// Same length, same PNG header and same trailer — only the middle bytes
    /// differ. The head/tail-only digest used to collide and show the wrong
    /// screenshot from the cache.
    func testImageCacheKeyDistinguishesMiddleBytes() {
        let header = "data:image/png;base64,"
        let head = String(repeating: "A", count: 10_000)
        let tail = String(repeating: "B", count: 10_000)
        let a = header + head + String(repeating: "C", count: 10_000) + tail
        let b = header + head + String(repeating: "D", count: 10_000) + tail

        XCTAssertEqual(a.count, b.count)
        XCTAssertNotEqual(ImageCache.cacheKey(for: a), ImageCache.cacheKey(for: b))
    }

    /// Cost must track the decoded bitmap, not the compressed source size: a
    /// PNG screenshot can be 10x smaller on disk than in memory.
    func testImageCacheCostUsesDecodedPixels() throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 100,
            pixelsHigh: 50,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let image = NSImage(size: NSSize(width: 100, height: 50))
        image.addRepresentation(bitmap)

        XCTAssertEqual(ImageCache.cost(of: image), 100 * 50 * 4)
    }

    // MARK: - Streaming delta buffer

    /// The buffer is trimmed with `String.suffix`, which counts Characters, so
    /// the bound must be expressed in Characters too. Wide glyphs must not let
    /// the buffer grow past the cap.
    func testPendingDeltaBufferIsBoundedForWideCharacters() {
        let store = SessionStore()
        store.selectedSessionID = "ses_audit_delta"

        store.appendForTesting(String(repeating: "汉", count: 70_000), partID: "part_audit")

        let bytes = store.pendingDeltaBytesForTesting(partID: "part_audit")
        XCTAssertGreaterThan(bytes, 0, "the delta should still be buffered, not dropped")
        // 64Ki characters at 3 bytes each is the ceiling for CJK text.
        XCTAssertLessThanOrEqual(bytes, 64 * 1024 * 3)
    }

    func testPendingDeltaBufferKeepsSmallDeltasIntact() {
        let store = SessionStore()
        store.selectedSessionID = "ses_audit_delta_small"

        store.appendForTesting("hello", partID: "part_small")
        store.appendForTesting(" world", partID: "part_small")

        XCTAssertEqual(store.pendingDeltaBytesForTesting(partID: "part_small"), "hello world".utf8.count)
    }

    // MARK: - Markdown notice filter vs. real headings

    /// `# ` is ordinary H1 syntax. Treating "# Reading … (…)" as model
    /// bookkeeping deleted a real heading from the answer, the copy buffer and
    /// the Markdown export.
    func testH1HeadingIsNotSwallowedAsSystemNotice() {
        XCTAssertFalse(isSystemNoticeLineForTesting("# Reading files (quick start)"))
        XCTAssertFalse(isSystemNoticeLineForTesting("# Searching (regex)"))
        XCTAssertFalse(isSystemNoticeLineForTesting("# Fetched results (2024)"))

        let text = "# Reading files (quick start)\n\nUse `cat`."
        XCTAssertEqual(visiblePartText(text, useMarkdown: true), text)
    }

    /// The memory/skill notices do carry a `# ` prefix, and must still be
    /// filtered so they never leak into the transcript.
    func testHashPrefixedMemoryNoticeIsStillFiltered() {
        XCTAssertTrue(isSystemNoticeLineForTesting("# Recalled memory (project)"))
        let text = "# Recalled memory (project)\n\nThe real answer."
        let visible = visiblePartText(text, useMarkdown: true)
        XCTAssertFalse(visible.contains("Recalled memory"))
        XCTAssertTrue(visible.contains("The real answer."))
    }

    // MARK: - Highlighter string scoping

    /// An unterminated quote used to swallow the rest of the block into the
    /// string colour, because `[^"\\]` also matches a newline.
    func testUnterminatedStringDoesNotSpanLines() {
        let code = "let a = \"abc\nlet b = \"def\"\nlet c = 1"
        let attributed = CodeHighlighter.highlight(code, language: "swift")

        var keywordCount = 0
        for run in attributed.runs where run.foregroundColor == Theme.syntaxKeyword {
            if String(attributed[run.range].characters) == "let" { keywordCount += 1 }
        }
        XCTAssertEqual(keywordCount, 3, "every `let` must keep its keyword colour")
    }

    // MARK: - Adopted process signalling

    /// A server adopted from a previous launch is not our child: it cannot be
    /// reaped with `waitpid`, so it must be flagged as such.
    func testAdoptedProcessIsNotMarkedAsChild() {
        let adopted = ProcessGroupLauncher.Launched(adopting: getpid())
        XCTAssertFalse(adopted.isChild)
        XCTAssertEqual(adopted.pid, getpid())
    }

    /// SIGKILL escalation used to probe `kill(-pid, 0)`, which fails for an
    /// adopted server that is not its own process-group leader and caused the
    /// process to survive a stop. The liveness probe must match the target
    /// that `signalTree` signals.
    func testAdoptedProcessLivenessProbeFallsBackToPID() {
        let adopted = ProcessGroupLauncher.Launched(adopting: getpid())
        XCTAssertTrue(ProcessGroupLauncher.Launched.isProcessAlive(adopted.pid))
        XCTAssertFalse(ProcessGroupLauncher.Launched.isProcessAlive(pid_t.max))
    }

    /// The menu-bar Quit item was added without a Simplified Chinese string,
    /// so it stayed English while every neighbouring item translated.
    func testMenuBarQuitIsLocalizedInSimplifiedChinese() {
        let sourceRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = sourceRoot
            .appendingPathComponent("Resources/zh-Hans.lproj/Localizable.strings")
        let strings = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        XCTAssertTrue(strings.contains("\"Quit\" = \"退出\";"))
    }

    // MARK: - PID record lifetime

    /// Stopping during an adoption probe must not delete the record of a
    /// server that is still alive: the next launch would lose the only way to
    /// adopt or reap it, and could start a second server on the same data
    /// directory.
    func testClearStalePIDRecordKeepsLiveProcess() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("deveco-pid-\(UUID().uuidString)")
        FileManager.default.createFile(
            atPath: url.path,
            contents: Data("\(getpid()):12345".utf8)
        )

        ServerManager.clearStalePIDRecord(at: url)

        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        try? FileManager.default.removeItem(at: url)
    }

    func testClearStalePIDRecordRemovesDeadProcess() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("deveco-pid-\(UUID().uuidString)")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        FileManager.default.createFile(
            atPath: url.path,
            contents: Data("\(process.processIdentifier):12345".utf8)
        )

        ServerManager.clearStalePIDRecord(at: url)

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try? FileManager.default.removeItem(at: url)
    }

    /// The Review panel caches colored patches by a length-prefixed FNV-1a
    /// digest. Equal-length patches must still land in different slots, and
    /// the rendered text must match the source line for line.
    func testDiffColorizerSeparatesSameLengthPatches() {
        let first = DiffColorizer.attributed(for: "+alpha")
        let second = DiffColorizer.attributed(for: "+bravo")

        XCTAssertEqual(String(first.characters), "+alpha\n")
        XCTAssertEqual(String(second.characters), "+bravo\n")
    }

    func testDiffColorizerIsStableAcrossCalls() {
        let patch = "@@ -1 +1 @@\n-old\n+new"
        let first = DiffColorizer.attributed(for: patch)
        let second = DiffColorizer.attributed(for: patch)

        XCTAssertEqual(String(first.characters), String(second.characters))
        // Every emitted line carries its own trailing newline.
        XCTAssertEqual(String(first.characters), patch + "\n")
    }

    // MARK: - Fenced code rendering

    /// A closing fence is Markdown structure, not source code. Leaving it in
    /// the snippet leaks ``` into the copied answer, the highlighter cache
    /// and the exported Markdown.
    func testFenceMarkersAreNotPartOfCodeSegment() {
        let markdown = "intro\n```swift\nlet a = 1\n```\n"
        let segments = parseMarkdownSegments(markdown)
        // The trailing newline after the closing fence is its own text
        // segment; the fence lines themselves must never enter the code body.
        let codeSegments = segments.compactMap { segment -> (String, String)? in
            guard case .code(let lang, let code) = segment else { return nil }
            return (lang, code)
        }
        XCTAssertEqual(codeSegments.count, 1)
        XCTAssertEqual(codeSegments.first?.0, "swift")
        XCTAssertEqual(codeSegments.first?.1, "let a = 1")

        // `visiblePartText` only filters system notices; fence markers stay in
        // the raw answer for the Markdown renderer to consume.
        let visible = visiblePartText(markdown, useMarkdown: true)
        XCTAssertTrue(visible.contains("```swift"))
        XCTAssertFalse(visible.contains("Recalled memory"))
    }

    /// A long-lived settings pane must not keep the clear button disabled
    /// after a prompt was sent from the chat window.
    func testPromptHistoryChangePostsNotification() {
        let expectation = expectation(forNotification: .promptHistoryDidChange, object: nil)
        let previous = AppSettings.promptHistory
        defer { AppSettings.promptHistory = previous }
        AppSettings.promptHistory = previous + ["a new prompt for the settings pane"]
        wait(for: [expectation], timeout: 1)
    }

}

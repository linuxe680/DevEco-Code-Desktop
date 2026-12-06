import XCTest
@testable import DevEcoCodeDesktop

/// Regression cover for the eighth audit pass.
///
/// 1. Markdown export dropped `file` parts: an image-only prompt exported as
///    an empty section, and a text+image message lost the image. The exported
///    line must also collapse `data:` payloads instead of dumping base64.
/// 2. Clicking a pasted screenshot wrote a fresh UUID-named copy into Caches
///    on every click and never removed it. Names are now content-derived so a
///    repeat click reuses one file, and `sweep()` clears old copies.
final class AuditRound8Tests: XCTestCase {

    private func session() -> Session {
        Session(id: "s_round8", title: "T", directory: nil, time: nil, revert: nil)
    }

    private func export(_ parts: [Part]) -> String {
        TranscriptExporter.markdown(
            session: session(),
            messages: [MessageRecord(info: MessageInfo(id: "m1", role: "user"), parts: parts)]
        )
    }

    // MARK: - Export keeps attachments

    func testExportIncludesFileAttachmentNameAndPath() {
        let markdown = export([
            Part(
                id: "p1", type: "file", mime: "image/png",
                filename: "shot.png", url: "file:///tmp/project/shot.png"
            ),
        ])
        XCTAssertTrue(markdown.contains("shot.png"), markdown)
        XCTAssertTrue(markdown.contains("file:///tmp/project/shot.png"), markdown)
    }

    func testExportCollapsesInlineAttachmentPayload() {
        let payload = "data:image/png;base64," + String(repeating: "A", count: 5_000)
        let markdown = export([
            Part(id: "p1", type: "file", mime: "image/png", filename: "shot.png", url: payload),
        ])
        XCTAssertTrue(markdown.contains("shot.png"), markdown)
        XCTAssertFalse(markdown.contains("base64"), "base64 must never reach the exported file:\n\(markdown)")
    }

    func testExportLabelsUnnamedInlineAttachment() {
        let markdown = export([
            Part(id: "p1", type: "file", mime: "application/pdf", url: "data:application/pdf;base64,AAAA"),
        ])
        XCTAssertTrue(
            markdown.contains(NSLocalizedString("Attachment", comment: "attachment label")),
            markdown
        )
    }

    func testExportSkipsInjectedFilePart() {
        let markdown = export([
            Part(
                id: "p1", type: "file", mime: "image/png",
                filename: "hidden.png", url: "file:///tmp/hidden.png", synthetic: true
            ),
        ])
        XCTAssertFalse(markdown.contains("hidden.png"), markdown)
    }

    // MARK: - Attachment temp files

    func testTempFileURLIsContentAddressed() {
        let data = Data("hello".utf8)
        let first = AttachmentTempStore.url(for: data, extension: "png")
        let second = AttachmentTempStore.url(for: data, extension: "png")
        XCTAssertNotNil(first)
        XCTAssertEqual(first, second, "the same attachment must reuse one cache file")
        XCTAssertTrue(first?.lastPathComponent.hasPrefix(AttachmentTempStore.filePrefix) == true)
        XCTAssertEqual(first?.pathExtension, "png")
        XCTAssertNotEqual(
            first,
            AttachmentTempStore.url(for: Data("other".utf8), extension: "png")
        )
    }

    func testSweepRemovesOnlyStaleAttachmentCopies() throws {
        guard let directory = AttachmentTempStore.directory() else {
            throw XCTSkip("no caches directory")
        }
        let stamp = UUID().uuidString
        let stale = directory.appendingPathComponent("\(AttachmentTempStore.filePrefix)\(stamp).png")
        let unrelated = directory.appendingPathComponent("round8-\(stamp).tmp")
        try Data("x".utf8).write(to: stale)
        try Data("x".utf8).write(to: unrelated)
        defer {
            try? FileManager.default.removeItem(at: stale)
            try? FileManager.default.removeItem(at: unrelated)
        }

        // A far-future "now" makes the freshly written copies look old.
        AttachmentTempStore.sweep(olderThan: 60, now: Date().addingTimeInterval(86_400))

        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: unrelated.path),
            "sweep must only touch names carrying its own prefix"
        )
    }
}

import XCTest
@testable import DevEcoCodeDesktop

/// Regression cover for the seventh audit pass.
///
/// Two contracts are pinned here:
/// 1. `stop()` clears the PID record from a detached task after a grace
///    period. If the user starts a new server inside that window, the record
///    must survive — an unconditional delete left a live server invisible to
///    adoption/reaping.
/// 2. Copying a message that carries a pasted image must not paste the whole
///    base64 payload into the clipboard.
final class AuditRound7Tests: XCTestCase {

    private var pidFile: URL!

    override func setUpWithError() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pid-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        pidFile = dir.appendingPathComponent("server.pid")
    }

    override func tearDownWithError() throws {
        if let pidFile {
            try? FileManager.default.removeItem(at: pidFile.deletingLastPathComponent())
        }
    }

    private func writeRecord(pid: Int32, port: UInt16 = 4096) throws {
        try "\(pid):\(port)".write(to: pidFile, atomically: true, encoding: .utf8)
    }

    // MARK: - PID record ownership

    func testClearPIDFileRemovesTheRecordItOwns() throws {
        try writeRecord(pid: 4242)
        ServerManager.clearPIDFile(ifMatching: 4242, at: pidFile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidFile.path))
    }

    func testClearPIDFileKeepsANewerServerRecord() throws {
        // Simulates: stop(old) → start(new) → old grace timer fires.
        try writeRecord(pid: 5252)
        ServerManager.clearPIDFile(ifMatching: 4242, at: pidFile)
        XCTAssertEqual(ServerManager.readPIDRecord(at: pidFile)?.pid, 5252)
    }

    func testClearPIDFileIsSafeWithoutARecord() {
        ServerManager.clearPIDFile(ifMatching: 4242, at: pidFile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidFile.path))
    }

    func testConcurrentPIDFileWritesAndClearKeepAValidRecord() throws {
        // Stop's grace timer can erase a record while start writes the next
        // one. The result may be the new record or no record, but never a
        // torn file that makes the next launch unable to adopt/reap.
        try writeRecord(pid: 4242)
        let clear = DispatchQueue(label: "pid-clear-\(UUID().uuidString)")
        let write = DispatchQueue(label: "pid-write-\(UUID().uuidString)")
        let done = DispatchGroup()

        for index in 0..<200 {
            done.enter()
            clear.async {
                ServerManager.clearPIDFile(ifMatching: 4242, at: self.pidFile)
                done.leave()
            }
            done.enter()
            write.async {
                ServerManager.writePIDFile(6_000 + Int32(index), port: 4096, at: self.pidFile)
                done.leave()
            }
        }
        guard done.wait(timeout: .now() + 10) == .success else {
            return XCTFail("PID file operations deadlocked")
        }

        if let record = ServerManager.readPIDRecord(at: pidFile) {
            XCTAssertEqual(record.port, 4096)
            XCTAssertTrue((6_000..<6_200).contains(record.pid))
        }
    }

    // MARK: - Attachment copy text

    func testAttachmentLineDropsInlineImagePayload() {
        let payload = "data:image/png;base64," + String(repeating: "A", count: 4_000)
        let line = MessageBubble.attachmentLine(
            filename: "shot.png",
            mime: "image/png",
            url: payload
        )
        XCTAssertEqual(line, "shot.png")
        XCTAssertFalse(line.contains("base64"))
    }

    func testAttachmentLinePlaceholderForUnnamedInlineImage() {
        let line = MessageBubble.attachmentLine(
            filename: nil,
            mime: "image/png",
            url: "data:image/png;base64,AAAA"
        )
        XCTAssertEqual(line, NSLocalizedString("Image", comment: "attachment label"))
    }

    func testAttachmentLinePlaceholderForUnnamedInlineFile() {
        let line = MessageBubble.attachmentLine(
            filename: "",
            mime: "application/pdf",
            url: "data:application/pdf;base64,AAAA"
        )
        XCTAssertEqual(line, NSLocalizedString("Attachment", comment: "attachment label"))
    }

    func testAttachmentLineKeepsRealFileURL() {
        let line = MessageBubble.attachmentLine(
            filename: "notes.md",
            mime: "text/markdown",
            url: "file:///tmp/project/notes.md"
        )
        XCTAssertEqual(line, "notes.md — file:///tmp/project/notes.md")
    }

    func testAttachmentLineHandlesURLOnly() {
        let line = MessageBubble.attachmentLine(
            filename: nil,
            mime: nil,
            url: "file:///tmp/project/a.png"
        )
        XCTAssertEqual(line, "file:///tmp/project/a.png")
    }
}

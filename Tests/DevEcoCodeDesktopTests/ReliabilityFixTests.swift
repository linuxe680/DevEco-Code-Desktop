import XCTest
@testable import DevEcoCodeDesktop

final class ReliabilityFixTests: XCTestCase {
    func testLogRedactionMasksSecrets() {
        let raw = "Authorization: Bearer sk-abcdefgh12345678 and key=sk-abcdefgh12345678"
        let redacted = ServerManager.redact(raw)
        XCTAssertFalse(redacted.contains("sk-abcdefgh12345678"))
        XCTAssertFalse(redacted.contains("abcdefgh12345678"))
        XCTAssertTrue(redacted.contains("REDACTED"))
    }

    func testLogRedactionLeavesNormalText() {
        let text = "deveco serve listening on 127.0.0.1:4096"
        XCTAssertEqual(ServerManager.redact(text), text)
    }

    /// The fast path skips the regexes unless a marker is present; these pin
    /// that the marker check is not narrower than the patterns it guards.
    func testLogRedactionFastPathStillCoversUppercaseMarkers() {
        XCTAssertFalse(ServerManager.redact("AUTHORIZATION: sk-abcdefgh12345678").contains("abcdefgh12345678"))
        XCTAssertFalse(ServerManager.redact("BEARER abcdefgh12345678").contains("abcdefgh12345678"))
    }

    /// A marker without a matching pattern must pass through unchanged — the
    /// guard may only skip work, never rewrite text.
    func testLogRedactionLeavesHarmlessMarkers() {
        for text in ["task-sk- short token", "authorization pending", "mask-abc123"] {
            XCTAssertEqual(ServerManager.redact(text), text)
        }
    }

    func testSSEMultipleFramesMixedTerminators() {
        let stream = EventStream()
        var types: [String] = []
        stream.onEvent = { types.append($0.type) }
        let chunk = Data((
            "data: {\"type\":\"a\"}\r\n\r\n" +
            "data: {\"type\":\"b\"}\n\n"
        ).utf8)
        stream.ingest(chunk)
        XCTAssertEqual(types, ["a", "b"])
    }

    func testSSEAlternatingLFCRFrameTerminator() {
        let stream = EventStream()
        var types: [String] = []
        stream.onEvent = { types.append($0.type) }
        let chunk = Data((
            "data: {\"type\":\"a\"}\n\r\n" +
            "data: {\"type\":\"b\"}\n\n"
        ).utf8)
        stream.ingest(chunk)
        XCTAssertEqual(types, ["a", "b"])
    }

    func testSSESplitFrameStillWorks() {
        let stream = EventStream()
        var types: [String] = []
        stream.onEvent = { types.append($0.type) }
        let frame = Data("data: {\"type\":\"你好\"}\n\n".utf8)
        let cut = frame.count - 3
        stream.ingest(frame.subdata(in: 0..<cut))
        stream.ingest(frame.subdata(in: cut..<frame.count))
        XCTAssertEqual(types, ["你好"])
    }

    func testProcessGroupLauncherForwardsChildOutput() throws {
        let pipe = Pipe()
        let config = ProcessGroupLauncher.Configuration(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf 'hello-from-child\\n'"],
            environment: [:],
            workingDirectory: FileManager.default.temporaryDirectory,
            stdout: pipe.fileHandleForWriting,
            stderr: pipe.fileHandleForWriting
        )
        let launched = try ProcessGroupLauncher.launch(config)
        defer { launched.terminate(gracePeriod: 0) }
        try pipe.fileHandleForWriting.close()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        XCTAssertEqual(String(data: data, encoding: .utf8), "hello-from-child\n")
    }

    func testServerEnvironmentPWDMatchesProjectDirectory() {
        let project = URL(fileURLWithPath: "/Users/example/Project")
        let environment = ServerManager.serverEnvironment(
            base: ["PWD": "/stale/path", "PATH": "/usr/bin"],
            dataDirectory: URL(fileURLWithPath: "/tmp/data"),
            executable: URL(fileURLWithPath: "/tmp/deveco/bin/deveco"),
            projectDirectory: project
        )
        XCTAssertEqual(environment["PWD"], project.path)
    }

    func testCLIEnvironmentPutsExecutableDirectoryFirst() {
        let executable = URL(fileURLWithPath: "/tmp/deveco-test/bin/deveco")
        let environment = ServerManager.cliEnvironment(
            base: ["PATH": "/usr/bin:/bin"],
            executable: executable
        )
        let path = environment["PATH"] ?? ""
        XCTAssertTrue(path.hasPrefix("/tmp/deveco-test/bin:"))
        XCTAssertTrue(path.hasSuffix("/usr/bin:/bin"))
    }

    func testWaitUntilExitReapsFinishedProcessGroup() throws {
        let pipe = Pipe()
        let config = ProcessGroupLauncher.Configuration(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "exit 0"],
            environment: [:],
            workingDirectory: FileManager.default.temporaryDirectory,
            stdout: pipe.fileHandleForWriting,
            stderr: pipe.fileHandleForWriting
        )
        let launched = try ProcessGroupLauncher.launch(config)
        try pipe.fileHandleForWriting.close()
        let started = Date()
        XCTAssertTrue(launched.waitUntilExit(timeout: 3))
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    @MainActor
    func testFirstFreePortDoesNotWrapAround() {
        let port = ServerManager.firstFreePort(from: 65_530)
        XCTAssertNotNil(port)
        XCTAssertGreaterThanOrEqual(port ?? 0, 65_530)
    }
}

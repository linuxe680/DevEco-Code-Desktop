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

    func testLogRedactionMasksHeaderEnvAndCliSecrets() {
        let samples = [
            "X-API-Key: abcdef123456",
            "PASSWORD=hunter2",
            "AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI",
            "mysql -psecret123",
        ]
        for text in samples {
            let redacted = ServerManager.redact(text)
            XCTAssertTrue(redacted.contains("REDACTED"), "not redacted: \(text)")
        }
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

    /// `server.log` is written from the main actor; a 20 KB tail is fine to
    /// keep, but the log file must not grow without bound across a long run.
    @MainActor
    func testServerLogTailIsBounded() {
        XCTAssertLessThanOrEqual(ServerManager.maxLogTailCharacters, 64 * 1024)
    }

    // MARK: Failure detail

    /// `deveco serve` always prints a password warning and a listening banner
    /// before anything goes wrong. Pasting the tail into the banner showed
    /// those lines as if they were the failure; only real error lines belong.
    func testFailureDetailSkipsStartupBanner() {
        let tail = """
        Warning: DEVECO_SERVER_PASSWORD is not set; server is unsecured.
        deveco server listening on http://127.0.0.1:4096
        Error: listen EADDRINUSE: address already in use 127.0.0.1:4096
        """
        XCTAssertEqual(
            ServerManager.failureDetail(from: tail),
            "Error: listen EADDRINUSE: address already in use 127.0.0.1:4096"
        )
    }

    func testFailureDetailIsNilWhenOnlyBannerWasLogged() {
        let tail = """
        Warning: DEVECO_SERVER_PASSWORD is not set; server is unsecured.
        deveco server listening on http://127.0.0.1:4096
        """
        XCTAssertNil(ServerManager.failureDetail(from: tail))
    }

    func testFailureDetailTrimsAndCapsLongLines() {
        let long = "Error: " + String(repeating: "x", count: 600)
        let detail = ServerManager.failureDetail(from: "  \(long)  ")
        XCTAssertEqual(detail?.count, 300)
        XCTAssertTrue(detail?.hasPrefix("Error: ") ?? false)
    }

    /// Node prints the source excerpt, the message, then stack frames. The
    /// banner used to show the last line (`at ModuleJob.run …`) instead of
    /// the cause.
    func testFailureDetailPrefersMessageOverStackFrames() {
        let tail = """
        Warning: DEVECO_SERVER_PASSWORD is not set; server is unsecured.
        deveco server listening on http://127.0.0.1:4096
        file:///private/tmp/err.mjs:1
        throw new Error('boom');
              ^

        Error: boom
            at file:///private/tmp/err.mjs:1:7
            at ModuleJob.run (node:internal/modules/esm/module_job:561:25)
            at async node:internal/modules/esm/loader:647:26

        Node.js v24.22.3
        """
        XCTAssertEqual(ServerManager.failureDetail(from: tail), "Error: boom")
    }

    // MARK: Restart gate

    func testRestartGateOnlyOneOwner() {
        var gate = RestartGate()
        let first = gate.begin()
        XCTAssertNotNil(first)
        XCTAssertNil(gate.begin(), "a second restart must not overlap the first")
        XCTAssertTrue(gate.owns(first!))
    }

    func testRestartGateCancelledRestartCannotBoot() {
        var gate = RestartGate()
        let token = gate.begin()!
        // Stop / restore while the restart is waiting for the old process.
        gate.cancel()
        XCTAssertFalse(gate.finish(token), "the cancelled restart must not release the gate")
        XCTAssertFalse(gate.inFlight)
        // A later, legitimate restart is still allowed.
        XCTAssertNotNil(gate.begin())
    }

    func testRestartGateFinishReleasesForNextRestart() {
        var gate = RestartGate()
        let token = gate.begin()!
        XCTAssertTrue(gate.finish(token))
        XCTAssertFalse(gate.inFlight)
        XCTAssertNotNil(gate.begin())
    }

    func testRestartGateStaleTokenCannotFinishNewRestart() {
        var gate = RestartGate()
        let stale = gate.begin()!
        gate.cancel()
        let current = gate.begin()!
        XCTAssertFalse(gate.finish(stale))
        XCTAssertTrue(gate.inFlight)
        XCTAssertTrue(gate.finish(current))
    }

    // MARK: Pending request recovery

    /// The refresh snapshot is authoritative, but an SSE card that arrived
    /// while the GET was in flight must survive and not be duplicated.
    func testPendingRequestReconciliationKeepsLateArrivals() {
        let existing = [
            PermissionRequest(id: "p_late", sessionID: "s1", permission: "bash", patterns: ["a"], action: nil),
            PermissionRequest(id: "p_answered", sessionID: "s1", permission: "edit", patterns: nil, action: nil),
        ]
        let fetched = [
            PermissionRequest(id: "p_answered", sessionID: "s1", permission: "edit", patterns: nil, action: nil),
            PermissionRequest(id: "p_offline", sessionID: "s2", permission: "read", patterns: ["b"], action: nil),
            PermissionRequest(id: "p_offline", sessionID: "s2", permission: "read", patterns: ["b"], action: nil),
        ]

        let merged = SessionStore.reconcilePendingRequests(
            existing: existing,
            fetched: fetched,
            arrivedDuringFetch: ["p_late"]
        )

        XCTAssertEqual(merged.map(\.id), ["p_late", "p_answered", "p_offline"])
    }

    /// When nothing arrived during the fetch the server snapshot replaces the
    /// old list, so cards answered in another client disappear on reconnect.
    func testPendingRequestReconciliationDropsStaleCards() {
        let existing = [
            UserQuestionRequest(
                id: "q_stale",
                sessionID: "s1",
                questions: [UserQuestionInfo(
                    question: "Continue?",
                    header: "Q",
                    options: [UserQuestionOption(label: "Yes", description: nil)],
                    multiple: nil,
                    details: nil,
                    custom: nil
                )]
            )
        ]
        let fetched: [UserQuestionRequest] = []

        let merged = SessionStore.reconcilePendingRequests(
            existing: existing,
            fetched: fetched,
            arrivedDuringFetch: []
        )

        XCTAssertTrue(merged.isEmpty)
    }


    func testSSEMultipleFramesMixedTerminators() {
        let stream = EventStream()
        stream.decodeSynchronouslyForTesting = true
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
        stream.decodeSynchronouslyForTesting = true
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
        stream.decodeSynchronouslyForTesting = true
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

    /// An adopted server that is a process-group leader keeps its group alive
    /// through a Node child even after the leader exits. `waitUntilExit` used
    /// to poll only the leader PID, so it reported "exited" while a child still
    /// held the port. It must poll the same target `signalTree` signals.
    func testAdoptedWaitUntilExitSeesLingeringGroupChild() throws {
        let pipe = Pipe()
        let config = ProcessGroupLauncher.Configuration(
            executable: URL(fileURLWithPath: "/bin/sh"),
            // Backgrounded `sleep` stays in the launcher's process group after
            // the shell exits, mimicking the deveco → Node tree.
            arguments: ["-c", "sleep 30 & sleep 0.6"],
            environment: [:],
            workingDirectory: FileManager.default.temporaryDirectory,
            stdout: pipe.fileHandleForWriting,
            stderr: pipe.fileHandleForWriting
        )
        let launched = try ProcessGroupLauncher.launch(config)
        try pipe.fileHandleForWriting.close()
        // Adopt while the leader is still alive so group leadership is captured.
        let adopted = ProcessGroupLauncher.Launched(adopting: launched.pid)
        XCTAssertTrue(adopted.ownsProcessGroup, "a SETPGROUP launch is a group leader")
        // Reap the leader; the backgrounded `sleep` keeps the group alive.
        waitpid(launched.pid, nil, 0)
        XCTAssertFalse(
            adopted.waitUntilExit(timeout: 0.3),
            "must not report the group exited while a child is still alive"
        )
        _ = kill(-launched.pid, SIGKILL)
    }

    /// A held port reservation must make the same port unbindable by another
    /// instance until it is released — this is the TOCTOU window closing.
    func testPortReservationBlocksConcurrentBindUntilReleased() {
        let port = ServerManager.firstFreePort(from: 49_000)!
        let reservation = ServerManager.bindPort(port)
        XCTAssertNotNil(reservation)
        XCTAssertNil(ServerManager.bindPort(port))
        close(reservation!)
        let afterRelease = ServerManager.bindPort(port)
        XCTAssertNotNil(afterRelease)
        if let afterRelease { close(afterRelease) }
    }

    @MainActor
    func testFirstFreePortDoesNotWrapAround() {
        let port = ServerManager.firstFreePort(from: 65_530)
        XCTAssertNotNil(port)
        XCTAssertGreaterThanOrEqual(port ?? 0, 65_530)
    }

    @MainActor
    func testRestartAfterStopWaitsForPreviousTermination() async throws {
        let started = expectation(description: "previous termination started")
        let gate = AsyncGate()
        let previous = Task.detached {
            started.fulfill()
            await gate.wait()
        }
        let server = ServerManager()
        server.setTerminationTaskForTesting(previous)
        await fulfillment(of: [started], timeout: 1)

        let waitTask = Task { @MainActor [weak server] in
            await server?.waitForPreviousTerminationForTesting()
        }
        await Task.yield()
        XCTAssertFalse(gate.isOpen)

        gate.open()
        await previous.value
        await waitTask.value
    }
}

private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false

    var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return opened
    }

    func wait() async {
        while !isOpen {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func open() {
        lock.lock()
        opened = true
        lock.unlock()
    }
}

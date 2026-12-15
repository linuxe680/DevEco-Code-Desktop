import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Launches a child process in its own process group so the entire tree
/// (e.g. `deveco` launcher → Node.js server) can be terminated together.
///
/// `Process.terminate()` only signals the direct child. The deveco CLI is a
/// `#!/usr/bin/env node` script that may exec/spawn Node; killing only the
/// launcher leaves an orphan listening on the port we just told the user was
/// stopped. `posix_spawn` with `POSIX_SPAWN_SETPGROUP` gives us a group leader
/// whose PID equals the group ID, so `kill(-pgid, …)` reaches every descendant.
enum ProcessGroupLauncher {
    struct Configuration {
        let executable: URL
        let arguments: [String]
        let environment: [String: String]
        let workingDirectory: URL
        let stdout: FileHandle
        let stderr: FileHandle
    }

    struct Launched: Sendable {
        let pid: pid_t
        /// `ps` start time of the group leader, captured at launch. Compared
        /// before the SIGKILL escalation so a recycled PID cannot be killed.
        let startTime: String?
        /// True when this process was launched by us. Only a direct child can
        /// be reaped with `waitpid`; a server adopted from a previous run has
        /// to be polled and signalled by PID instead.
        let isChild: Bool
        /// True when signalling `-pid` reaches a process group this app owns.
        /// Captured once at construction: for an adopted server the
        /// group-leader probe must run while the leader is still alive.
        /// Re-probing `getpgid` later fails after the leader exits and would
        /// silently downgrade to a leader-only signal, missing Node children
        /// that still hold the port and data directory.
        let ownsProcessGroup: Bool

        init(pid: pid_t, startTime: String?, isChild: Bool = true, ownsProcessGroup: Bool? = nil) {
            self.pid = pid
            self.startTime = startTime
            self.isChild = isChild
            self.ownsProcessGroup = ownsProcessGroup ?? isChild
        }

        /// Takes over a server that outlived the previous launch. It is not our
        /// child, so it cannot be reaped and its start time must be read back
        /// from `ps` to keep the PID-reuse guard meaningful.
        init(adopting pid: pid_t) {
            self.pid = pid
            self.startTime = Self.leaderStartTime(pid)
            self.isChild = false
            self.ownsProcessGroup = getpgid(pid) == pid
        }

        /// Signals the tree. A child owns its own process group (see `launch`),
        /// so the negative PID reaches every descendant. An adopted process may
        /// have been started outside this app; it was checked for group
        /// leadership when adopted, so use that captured fact rather than a
        /// probe that fails once the leader has already exited.
        private func signalTree(_ sig: Int32) {
            guard pid > 0 else { return }
            if ownsProcessGroup {
                _ = kill(-pid, sig)
            } else {
                _ = kill(pid, sig)
            }
        }

        /// Sends SIGTERM to the whole group. If the group is still alive after
        /// `gracePeriod`, escalates to SIGKILL so no orphan can survive.
        func terminate(gracePeriod: TimeInterval = 1.5) {
            let group = pid
            guard group > 0 else { return }
            signalTree(SIGTERM)
            guard gracePeriod > 0 else { return }
            let expectedStart = startTime
            let signalsGroup = ownsProcessGroup
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + gracePeriod
            ) { [self] in
                // Probe the same target `signalTree` will signal. An adopted
                // server that is not a process-group leader has no group to
                // probe (and no group to kill), so check its PID instead.
                guard isTargetAlive(signalsGroup: signalsGroup) else { return }
                // Skip only when a *live* leader is no longer the process we
                // launched (PID reuse). A leader that already exited reports no
                // start time at all; treating that as "different" skipped the
                // SIGKILL entirely and left its children holding the port.
                if let expectedStart, let currentStart = Self.leaderStartTime(group),
                   currentStart != expectedStart {
                    return
                }
                self.signalTree(SIGKILL)
            }
        }

        private func isTargetAlive(signalsGroup: Bool) -> Bool {
            if signalsGroup {
                return kill(-pid, 0) == 0 || errno == EPERM
            }
            return Self.isProcessAlive(pid)
        }

        /// Immediate SIGKILL, honouring the same child/adopted distinction as
        /// `terminate`. Callers that timed out waiting for a graceful exit use
        /// this instead of signalling the group directly, which would miss an
        /// adopted server that is not a group leader.
        func forceKill() {
            signalTree(SIGKILL)
        }

        internal static func isProcessAlive(_ pid: pid_t) -> Bool {
            kill(pid, 0) == 0 || errno == EPERM
        }

        fileprivate static func leaderStartTime(_ pid: pid_t) -> String? {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/ps")
            task.arguments = ["-p", String(pid), "-o", "lstart="]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            guard (try? task.run()) != nil else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? nil : text
        }

        /// Blocks the calling thread until every process in the group is gone.
        /// Returns false when the group is still alive after `timeout`.
        @discardableResult
        func waitUntilExit(timeout: TimeInterval = 5) -> Bool {
            let group = pid
            guard group > 0 else { return true }
            let deadline = Date().addingTimeInterval(timeout)
            // An adopted server is not our child, so `waitpid` reports ECHILD
            // immediately and the group probe below would misread that as
            // "already exited". Poll the process itself instead.
            guard isChild else {
                // An adopted server may be its own process-group leader. When
                // it is, `signalTree` terminates the *group* (`kill(-pgid)`),
                // but a lingering child (Node) can survive the leader. Poll
                // the exact target `signalTree` signals; polling only the
                // leader would report "exited" while children still hold the
                // port/data directory and suppress the caller's escalation.
                let isAlive: () -> Bool = ownsProcessGroup
                    ? { kill(-group, 0) == 0 || errno == EPERM }
                    : { Self.isProcessAlive(group) }
                while Date() < deadline {
                    if !isAlive() { return true }
                    Thread.sleep(forTimeInterval: 0.05)
                }
                return !isAlive()
            }
            var leaderReaped = false
            while Date() < deadline {
                if !leaderReaped {
                    var status: Int32 = 0
                    let result = waitpid(group, &status, WNOHANG)
                    // The leader is this process's direct child, so it must be
                    // reaped here: a zombie would keep `kill(-pgid, 0)`
                    // succeeding forever.
                    leaderReaped = result == group || (result == -1 && errno == ECHILD)
                }
                if leaderReaped, kill(-group, 0) != 0, errno == ESRCH { return true }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return leaderReaped && kill(-group, 0) != 0 && errno == ESRCH
        }
    }

    static func launch(_ config: Configuration) throws -> Launched {
        var attributes: posix_spawnattr_t? = nil
        let initResult = posix_spawnattr_init(&attributes)
        guard initResult == 0 else { throw spawnError(initResult, operation: "posix_spawnattr_init") }
        defer { posix_spawnattr_destroy(&attributes) }

        var flags: Int16 = 0
        let flagsResult = posix_spawnattr_getflags(&attributes, &flags)
        guard flagsResult == 0 else { throw spawnError(flagsResult, operation: "posix_spawnattr_getflags") }
        flags |= Int16(POSIX_SPAWN_SETPGROUP)
        let setFlagsResult = posix_spawnattr_setflags(&attributes, flags)
        guard setFlagsResult == 0 else { throw spawnError(setFlagsResult, operation: "posix_spawnattr_setflags") }
        let setGroupResult = posix_spawnattr_setpgroup(&attributes, 0)
        guard setGroupResult == 0 else { throw spawnError(setGroupResult, operation: "posix_spawnattr_setpgroup") }

        var fileActions: posix_spawn_file_actions_t? = nil
        let actionsInit = posix_spawn_file_actions_init(&fileActions)
        guard actionsInit == 0 else { throw spawnError(actionsInit, operation: "posix_spawn_file_actions_init") }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        // posix_spawn uses execve semantics (no PATH search); caller passes an
        // absolute executable path. Change the child's cwd via file actions so
        // the parent app's cwd is never touched.
        if #available(macOS 26.0, *) {
            let result = config.workingDirectory.path.withCString {
                posix_spawn_file_actions_addchdir(&fileActions, $0)
            }
            guard result == 0 else { throw spawnError(result, operation: "addchdir") }
        } else {
            let result = config.workingDirectory.path.withCString {
                posix_spawn_file_actions_addchdir_np(&fileActions, $0)
            }
            guard result == 0 else { throw spawnError(result, operation: "addchdir_np") }
        }

        // Wire the child's stdout/stderr to the caller's handles. Without
        // this, the deveco server's output goes nowhere: the log tail stays
        // empty and crash diagnostics (e.g. "node: No such file") are lost.
        let stdoutResult = posix_spawn_file_actions_adddup2(
            &fileActions, config.stdout.fileDescriptor, Int32(STDOUT_FILENO)
        )
        guard stdoutResult == 0 else { throw spawnError(stdoutResult, operation: "adddup2(stdout)") }
        let stderrResult = posix_spawn_file_actions_adddup2(
            &fileActions, config.stderr.fileDescriptor, Int32(STDERR_FILENO)
        )
        guard stderrResult == 0 else { throw spawnError(stderrResult, operation: "adddup2(stderr)") }

        var argv: [UnsafeMutablePointer<CChar>?] = []
        var envp: [UnsafeMutablePointer<CChar>?] = []
        defer {
            for pointer in argv { free(pointer) }
            for pointer in envp { free(pointer) }
        }
        argv.append(strdup(config.executable.path))
        for argument in config.arguments {
            argv.append(strdup(argument))
        }
        argv.append(nil)
        for (key, value) in config.environment {
            envp.append(strdup("\(key)=\(value)"))
        }
        envp.append(nil)

        var pid: pid_t = 0
        let spawnResult = argv.withUnsafeMutableBufferPointer { argvBuffer in
            envp.withUnsafeMutableBufferPointer { envpBuffer in
                posix_spawn(
                    &pid,
                    config.executable.path,
                    &fileActions,
                    &attributes,
                    argvBuffer.baseAddress,
                    envpBuffer.baseAddress
                )
            }
        }
        guard spawnResult == 0 else { throw spawnError(spawnResult, operation: "posix_spawn") }

        return Launched(pid: pid, startTime: Launched.leaderStartTime(pid))
    }

    private static func spawnError(_ code: Int32, operation: String) -> Error {
        NSError(
            domain: "ProcessGroupLauncher",
            code: Int(code),
            userInfo: [NSLocalizedDescriptionKey: "\(operation) failed: \(String(cString: strerror(code)))"]
        )
    }
}

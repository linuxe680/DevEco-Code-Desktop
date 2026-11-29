import Foundation
import AppKit
import os

/// Serializes stop-then-start sequences. A restart owns the gate with a
/// token; a Stop, quit or data restore cancels the gate, so the stale restart
/// cannot boot a replacement after the user asked for the server to stay down.
struct RestartGate {
    private(set) var inFlight = false
    private(set) var token: UInt64 = 0

    /// Claims the gate. Returns nil when a restart already owns it.
    mutating func begin() -> UInt64? {
        guard !inFlight else { return nil }
        inFlight = true
        token &+= 1
        return token
    }

    /// Invalidates any restart currently waiting on the old process group.
    mutating func cancel() {
        token &+= 1
        inFlight = false
    }

    func owns(_ candidate: UInt64) -> Bool {
        inFlight && token == candidate
    }

    /// Releases the gate only for the restart that still owns it.
    @discardableResult
    mutating func finish(_ candidate: UInt64) -> Bool {
        guard owns(candidate) else { return false }
        inFlight = false
        return true
    }
}

@MainActor
final class ServerManager: ObservableObject {
    enum State: String {
        case stopped, starting, running, failed
    }

    enum FailureReason: String {
        case devecoMissing, noFreePort, launchFailed, unhealthy, exited

        var label: String {
            switch self {
            case .devecoMissing: return NSLocalizedString("deveco CLI not found", comment: "")
            case .noFreePort: return NSLocalizedString("No free local port", comment: "")
            case .launchFailed: return NSLocalizedString("Failed to launch deveco serve", comment: "")
            case .unhealthy: return NSLocalizedString("Server did not become healthy", comment: "")
            case .exited: return NSLocalizedString("Server exited unexpectedly", comment: "")
            }
        }
    }

    /// Everything `launchServer` needs from the slow lookups: the CLI path,
    /// a free port, the log/data locations and the child environment. Built
    /// on a background task — on a first launch each resolution can spawn
    /// `/bin/sh -c "command -v …"` and block on its output.
    struct StartupPlan: Sendable {
        let executable: URL
        let port: UInt16
        let dataDirectory: URL
        let logURL: URL
        let environment: [String: String]
    }

    enum StartupOutcome: Sendable {
        case ready(StartupPlan)
        case devecoMissing
        case noFreePort
    }

    @Published var state: State = .stopped
    @Published var projectDirectory: URL
    @Published private(set) var recentProjects: [URL] = []
    @Published var logTail = ""
    @Published var errorMessage: String?
    @Published private(set) var failureReason: FailureReason?
    @Published private(set) var serverVersion: String?

    private(set) var port: UInt16 = 4096

    /// Handle to the managed server's process group. Replaces `Process` so
    /// `stop()` can terminate the deveco launcher *and* its Node children.
    private var serverProcess: ProcessGroupLauncher.Launched?
    private var monitorTask: Task<Void, Never>?
    private var outputPipe: Pipe?
    private var outputReader: FileHandle?
    private var outputReadQueue: DispatchQueue?
    private var logHandle: FileHandle?
    private var healthTask: Task<Void, Never>?
    private var startupActivity: NSObjectProtocol?
    /// Owns stop-then-start sequences (project switch, failed-boot retry).
    private var restartGate = RestartGate()
    /// Guards against two concurrent cold-start plans (the expensive binary /
    /// port / directory resolution that runs before `launchServer`).
    private var startupInFlight = false
    /// Incremented on every start/stop so a cancelled health task can tell it
    /// no longer owns the current launch's state.
    private var launchGeneration = 0

    var candidateURL: URL {
        URL(string: "http://127.0.0.1:\(port)")!
    }

    var baseURL: URL? {
        state == .running ? candidateURL : nil
    }

    private static let directoryKey = "projectDirectory"
    private static let recentsKey = "recentProjectPaths"
    private static let maxRecents = 8

    init() {
        if let saved = UserDefaults.standard.string(forKey: Self.directoryKey) {
            projectDirectory = URL(fileURLWithPath: saved)
        } else {
            projectDirectory = FileManager.default.homeDirectoryForCurrentUser
        }
        let paths = UserDefaults.standard.stringArray(forKey: Self.recentsKey) ?? []
        recentProjects = paths
            .filter { FileManager.default.fileExists(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = NSLocalizedString("Use This Folder", comment: "")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openProject(url)
    }

    /// Switches the managed project and restarts the server if needed.
    func openProject(_ url: URL) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return }
        projectDirectory = url
        UserDefaults.standard.set(url.path, forKey: Self.directoryKey)
        rememberRecent(url)
        if state != .stopped {
            requestRestart()
        }
    }

    private func rememberRecent(_ url: URL) {
        var recents = recentProjects.filter { $0.path != url.path }
        recents.insert(url, at: 0)
        if recents.count > Self.maxRecents {
            recents = Array(recents.prefix(Self.maxRecents))
        }
        recentProjects = recents
        UserDefaults.standard.set(recents.map(\.path), forKey: Self.recentsKey)
    }

    func start() {
        if serverProcess != nil {
            if state == .starting {
                // A previous boot may still be finishing; let a foreground
                // event re-probe instead of silently doing nothing.
                recheckHealthIfNeeded()
                return
            }
            if state == .failed {
                // A failed/unhealthy boot can leave a live child behind.
                // Retry means "replace it", not "do nothing".
                requestRestart()
            } else {
                return
            }
            return
        }
        guard !startupInFlight, !restartGate.inFlight else { return }
        beginStartupActivity()
        launchGeneration += 1
        let generation = launchGeneration
        state = .starting
        errorMessage = nil
        failureReason = nil
        logTail = ""
        startupInFlight = true
        // A previous run may have been killed before `applicationWillTerminate`
        // (pkill, crash, force quit), leaving `deveco serve` orphaned on an
        // old port. Reap it off the main thread: `ps` + the SIGTERM grace
        // loop used to freeze the UI for up to a second on every launch.
        //
        // The plan is built in the same detached task: binary/Node discovery
        // can fall back to a blocking `/bin/sh -c "command -v …"`, and the
        // port probe plus the log directory setup touch the disk. All of it
        // used to run on the main actor before the first frame.
        Task { @MainActor [weak self] in
            guard let self else { return }
            let project = self.projectDirectory
            let plan = await Task.detached(priority: .userInitiated) {
                ServerManager.reapOrphanedServer()
                return ServerManager.prepareStartupPlan(projectDirectory: project)
            }.value
            guard generation == self.launchGeneration else { return }
            self.startupInFlight = false
            // A project switch during the plan could not start its own
            // restart (the startup was in flight), and this plan still points
            // at the old project. Discard it and boot again.
            if project != self.projectDirectory {
                self.start()
                return
            }
            self.launchServer(generation: generation, plan: plan)
        }
    }

    /// The slow half of a cold start: binary/Node discovery, port selection and
    /// the data/log directory setup. `nonisolated` so it runs off the main
    /// actor; every step is a pure function of settings and the filesystem.
    /// Both the support directory and the resolver are injectable so tests can
    /// exercise this without touching the real app data or shelling out.
    nonisolated static func prepareStartupPlan(
        projectDirectory: URL,
        supportDirectory: URL = SupportPaths.applicationSupportDirectory,
        resolveExecutable: () -> URL? = { resolveDevecoExecutable() }
    ) -> StartupOutcome {
        guard let executable = resolveExecutable() else { return .devecoMissing }

        // Pick a free port so a leftover server from an earlier run (or a
        // second app instance) cannot collide or answer the health check.
        let basePort = UInt16(max(1024, min(AppSettings.basePort, 65_000)))
        guard let port = firstFreePort(from: basePort) else { return .noFreePort }

        let support = supportDirectory
        let dataDirectory = support.appendingPathComponent("deveco-data", isDirectory: true)
        let logURL = support.appendingPathComponent("server.log")

        // deveco's launcher is a `#!/usr/bin/env node` script, so the child
        // needs Node.js on PATH even though GUI apps get a minimal PATH.
        let environment = serverEnvironment(
            dataDirectory: dataDirectory,
            executable: executable,
            projectDirectory: projectDirectory
        )
        return .ready(StartupPlan(
            executable: executable,
            port: port,
            dataDirectory: dataDirectory,
            logURL: logURL,
            environment: environment
        ))
    }

    private func launchServer(generation: Int, plan: StartupOutcome) {
        guard generation == launchGeneration, state == .starting else { return }
        let executable: URL
        let port: UInt16
        let dataDirectory: URL
        let logURL: URL
        let environment: [String: String]
        switch plan {
        case .ready(let ready):
            executable = ready.executable
            port = ready.port
            dataDirectory = ready.dataDirectory
            logURL = ready.logURL
            environment = ready.environment
        case .devecoMissing:
            // GUI apps are launched by launchd with a minimal PATH, so
            // `env deveco` does not work; the binary is resolved explicitly.
            state = .failed
            failureReason = .devecoMissing
            errorMessage = NSLocalizedString(
                "Could not find the deveco CLI. Install it globally, or set its full path in Settings → Server.",
                comment: ""
            )
            endStartupActivity()
            return
        case .noFreePort:
            state = .failed
            failureReason = .noFreePort
            errorMessage = NSLocalizedString("No free local port available to start deveco serve.", comment: "")
            endStartupActivity()
            return
        }
        self.port = port

        // Create and truncate the log only after the plan survived the
        // generation check. A detached plan that has since been superseded by
        // a stop/restore could otherwise truncate the newer run's log.
        try? FileManager.default.createDirectory(
            at: logURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? FileManager.default.createDirectory(
            at: dataDirectory,
            withIntermediateDirectories: true
        )
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        if let logHandle = try? FileHandle(forWritingTo: logURL) {
            try? logHandle.truncate(atOffset: 0)
            try? logHandle.close()
        }

        // stdout/stderr 汇入同一个 Pipe，由本进程读取后写入日志文件并更新 logTail。
        let output = Pipe()
        outputPipe = output
        // Take ownership of the read end before launching: if `launch` throws,
        // `cleanUpIO()` must close both ends, otherwise every failed launch
        // leaks one descriptor.
        outputReader = output.fileHandleForReading
        logHandle = try? FileHandle(forWritingTo: logURL)

        let config = ProcessGroupLauncher.Configuration(
            executable: executable,
            arguments: ["serve", "--port", String(port), "--hostname", "127.0.0.1"],
            environment: environment,
            workingDirectory: projectDirectory,
            stdout: output.fileHandleForWriting,
            stderr: output.fileHandleForWriting
        )

        let launched: ProcessGroupLauncher.Launched
        do {
            launched = try ProcessGroupLauncher.launch(config)
            serverProcess = launched
            Self.writePIDFile(launched.pid)
            Log.server.info("deveco serve launched on port \(self.port) (project: \(self.projectDirectory.path, privacy: .public))")
        } catch {
            serverProcess = nil
            cleanUpIO()
            state = .failed
            failureReason = .launchFailed
            errorMessage = UserFacingError.message(error)
            Log.server.error("launch failed: \(error.localizedDescription, privacy: .public)")
            endStartupActivity()
            return // 不再启动健康检查
        }

        // NEVER call `availableData` on the main actor: it blocks until the
        // child writes. A dedicated serial queue owns the readability handler
        // and FileHandle; cleanUpIO removes the handler there before closing.
        let reader = output.fileHandleForReading
        outputReadQueue = DispatchQueue(label: "deveco.server.output")
        outputReadQueue?.sync { [weak self] in
            guard let self else { return }
            reader.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty else {
                    handle.readabilityHandler = nil
                    return
                }
                let text = String(data: data, encoding: .utf8)
                    ?? String(decoding: data, as: UTF8.self)
                Task { @MainActor [weak self] in self?.appendLog(text) }
            }
        }
        outputReader = reader

        // 监控子进程退出
        let launchedPID = launched.pid
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                let status = waitpid(launchedPID, nil, WNOHANG)
                if status == launchedPID || (status == -1 && errno == ECHILD) {
                    await MainActor.run { self?.handleTermination(expectedPID: launchedPID) }
                    return
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }

        healthTask = Task { [weak self] in
            await self?.waitForHealth(generation: generation)
        }
    }

    func stop() {
        guard let launched = teardown() else { return }
        // 终止整个进程组（deveco 启动器 + Node 服务），避免孤儿进程占端口。
        launched.terminate()
        // The monitor task is cancelled above, so reap the direct child here;
        // otherwise repeated stop/start cycles accumulate zombies.
        Task.detached(priority: .utility) {
            launched.waitUntilExit(timeout: 3)
        }
    }

    /// Starts one restart sequence, if none owns the gate already. Every
    /// restart gets a token so only the sequence that still owns the gate may
    /// clear it and boot again.
    private func requestRestart() {
        guard let token = restartGate.begin() else { return }
        Task { @MainActor [weak self] in
            await self?.restartAfterStop(token: token)
        }
    }

    /// Shared body of the project-switch / failed-boot retry sequences: stop
    /// completely, then boot again — unless a stop, quit or data restore
    /// superseded this restart while it was waiting for the old process group.
    private func restartAfterStop(token: UInt64) async {
        // The restart itself tears the server down, so this teardown must not
        // cancel the token it is running under.
        await stopAndWait(cancelRestart: false)
        guard restartGate.finish(token) else { return }
        start()
    }

    /// Stops the server and waits until its whole process group has exited.
    /// Restoring data must not race a still-running server that holds the
    /// data directory open.
    func stopAndWait(timeout: TimeInterval = 5, cancelRestart: Bool = true) async {
        guard let launched = teardown(cancelRestart: cancelRestart) else { return }
        launched.terminate(gracePeriod: 0)
        let exited = await Task.detached(priority: .userInitiated) {
            launched.waitUntilExit(timeout: timeout)
        }.value
        if !exited {
            _ = kill(-launched.pid, SIGKILL)
            _ = await Task.detached(priority: .userInitiated) {
                launched.waitUntilExit(timeout: 1)
            }.value
        }
    }

    /// Synchronous shutdown for `applicationWillTerminate`. The old `stop()`
    /// only scheduled a SIGKILL 1.5s later on a global queue; that closure
    /// died with the app, and the PID file was already deleted, so the next
    /// launch could not reap the surviving `deveco serve`.
    func stopForTermination(timeout: TimeInterval = 2) {
        guard let launched = teardown(clearPIDFile: false) else { return }
        launched.terminate(gracePeriod: 0)
        var exited = launched.waitUntilExit(timeout: timeout)
        if !exited {
            _ = kill(-launched.pid, SIGKILL)
            exited = launched.waitUntilExit(timeout: 1)
        }
        if exited {
            Self.writePIDFile(nil)
        }
    }

    /// Cancels monitors and clears app state, returning the process group that
    /// still needs to be signalled.
    private func teardown(
        clearPIDFile: Bool = true,
        cancelRestart: Bool = true
    ) -> ProcessGroupLauncher.Launched? {
        launchGeneration += 1
        startupInFlight = false
        if cancelRestart {
            restartGate.cancel()
        }
        healthTask?.cancel()
        healthTask = nil
        monitorTask?.cancel()
        monitorTask = nil
        endStartupActivity()
        state = .stopped
        errorMessage = nil
        failureReason = nil
        guard let launched = serverProcess else {
            cleanUpIO()
            return nil
        }
        self.serverProcess = nil
        if clearPIDFile {
            Self.writePIDFile(nil)
        }
        cleanUpIO()
        return launched
    }

    private func isServerAlive(_ launched: ProcessGroupLauncher.Launched) -> Bool {
        kill(launched.pid, 0) == 0 || errno == EPERM
    }

    private func waitForHealth(generation: Int) async {
        for _ in 0..<80 {
            guard generation == launchGeneration else { return }
            if Task.isCancelled {
                endStartupActivity()
                return
            }
            // 进程在健康检查期间退出则交给 monitorTask 报失败。
            guard let launched = serverProcess, isServerAlive(launched) else {
                endStartupActivity()
                return
            }
            let healthy = await probeHealth()
            // The probe can outlive a stop/start; only the process it was
            // started for may transition to running.
            guard generation == launchGeneration, !Task.isCancelled,
                  serverProcess?.pid == launched.pid else { return }
            if healthy, isServerAlive(launched) {
                markRunning()
                Task { [weak self] in await self?.loadServerVersion() }
                return
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        guard generation == launchGeneration, state == .starting else { return }
        state = .failed
        failureReason = .unhealthy
        errorMessage = Self.failureDetail(from: logTail).map {
            String(
                format: NSLocalizedString("deveco serve did not become healthy. %@", comment: ""),
                $0
            )
        } ?? NSLocalizedString(
            "deveco serve did not become healthy. Check the server log for details.",
            comment: ""
        )
        endStartupActivity()
    }

    /// A short, uncached probe. `URLSession.shared.data(from:)` can inherit
    /// long default timeouts when the app is being throttled in the
    /// background; the explicit timeout keeps startup feedback responsive.
    private func probeHealth() async -> Bool {
        var request = URLRequest(url: candidateURL.appendingPathComponent("global/health"))
        request.timeoutInterval = 1.2
        request.cachePolicy = .reloadIgnoringCacheData
        do {
            let (_, response) = try await Self.ephemeralSession.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    private static let ephemeralSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringCacheData
        return URLSession(configuration: configuration)
    }()

    /// Called when the app becomes active. App Nap can suspend the boot task
    /// while the app is in the background even though the server is already
    /// healthy, leaving the UI stuck on "Starting…".
    func recheckHealthIfNeeded() {
        guard state == .starting || state == .failed else { return }
        guard let launched = serverProcess, isServerAlive(launched) else { return }
        Task { [weak self] in
            guard let self else { return }
            let healthy = await self.probeHealth()
            guard healthy, (self.state == .starting || self.state == .failed) else { return }
            // A stop/start while the probe was in flight must not mark the
            // replacement process as running.
            guard self.serverProcess?.pid == launched.pid else { return }
            self.markRunning()
        }
    }

    private func markRunning() {
        // 只有在启动中或显式复查态才能置为 running，防止失败态被误改。
        guard state == .starting || state == .failed else { return }
        Log.server.info("health check passed — server ready")
        state = .running
        errorMessage = nil
        failureReason = nil
        endStartupActivity()
        clearPendingRestoreBackupIfNeeded()
        Task { [weak self] in await self?.loadServerVersion() }
    }

    private func loadServerVersion() async {
        struct Health: Decodable { let version: String? }
        var request = URLRequest(url: candidateURL.appendingPathComponent("global/health"))
        request.timeoutInterval = 2
        request.cachePolicy = .reloadIgnoringCacheData
        do {
            let (data, response) = try await Self.ephemeralSession.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return }
            let health = try JSONDecoder.deveco.decode(Health.self, from: data)
            serverVersion = health.version
        } catch {
            serverVersion = nil
        }
    }

    private func beginStartupActivity() {
        guard startupActivity == nil else { return }
        startupActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "Starting deveco server"
        )
    }

    private func endStartupActivity() {
        guard let startupActivity else { return }
        ProcessInfo.processInfo.endActivity(startupActivity)
        self.startupActivity = nil
    }

    private func handleTermination(expectedPID: pid_t) {
        // 只有我们主动终止时才跳过错误提示；monitorTask 感知到退出后调用。
        guard state != .stopped else { return }
        // A monitor from a previous run can wake up after stop()/start() and
        // would otherwise mark the freshly launched server as failed.
        guard serverProcess?.pid == expectedPID else { return }
        serverProcess = nil
        monitorTask?.cancel()
        monitorTask = nil
        cleanUpIO()
        endStartupActivity()
        state = .failed
        failureReason = .exited
        Log.server.error("deveco serve exited unexpectedly")
        // Keep both the marker check and the displayed detail on the same
        // window. The full 20KB tail can still contain "node: No such file"
        // from a previous launch, which used to produce a misleading "Node.js
        // missing" message for an unrelated crash.
        let tail = Self.redact(String(logTail.suffix(400)))
        let looksLikeMissingNode = tail.localizedCaseInsensitiveContains("node: No such file")
        let generation = launchGeneration
        let detail = Self.failureDetail(from: tail)
        // `resolveNodeDirectory()` can shell out (`command -v node`) and scan
        // versioned installs. Running it here used to freeze the main actor
        // for seconds exactly when the UI needs to show the failure.
        Task { [weak self] in
            let nodeDirectory = looksLikeMissingNode
                ? await Task.detached(priority: .userInitiated) {
                    ServerManager.resolveNodeDirectory()
                }.value
                : nil
            guard let self,
                  self.launchGeneration == generation,
                  self.state == .failed,
                  self.serverProcess == nil else { return }
            if looksLikeMissingNode {
                self.errorMessage = String(
                    format: NSLocalizedString(
                        "deveco serve could not find Node.js. Set the Node.js path in Settings → Server. Auto-detected: %@.",
                        comment: ""
                    ),
                    nodeDirectory ?? NSLocalizedString("not found", comment: "")
                )
            } else {
                self.errorMessage = detail.map {
                    String(format: NSLocalizedString("deveco serve exited. %@", comment: ""), $0)
                } ?? NSLocalizedString(
                    "deveco serve exited. Check the server log for details.",
                    comment: ""
                )
            }
        }
    }

    /// Picks the line worth showing from a raw server log tail.
    ///
    /// `deveco serve` prints a startup banner and a password warning before
    /// any real failure, so pasting the tail into the banner showed lines such
    /// as "Warning: DEVECO_SERVER_PASSWORD is not set; server is unsecured."
    /// as if they were the cause of the crash. Prefer the first real error
    /// line: Node prints the message before its stack frames, so taking the
    /// last non-banner line surfaced `at ModuleJob.run …` instead of the
    /// cause. Drop the whole tail when nothing is left.
    nonisolated static func failureDetail(from logTail: String) -> String? {
        let bannerPrefixes = [
            "warning:",
            "deveco server listening on",
            "server is unsecured",
        ]
        let noisePrefixes = [
            "at ",
            "^",
            "node.js v",
            "file://",
        ]
        let lines = logTail
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        func isBanner(_ candidate: String) -> Bool {
            let lowered = candidate.lowercased()
            return bannerPrefixes.contains(where: { lowered.hasPrefix($0) })
        }
        func isNoise(_ candidate: String) -> Bool {
            let lowered = candidate.lowercased()
            return noisePrefixes.contains(where: { lowered.hasPrefix($0) })
        }
        // A line that *starts* with an error marker wins over position, so a
        // message after a source excerpt is still preferred to its stack
        // frames. "throw new Error(…)" is a source excerpt, not the message.
        let markers = [
            "error:", "error ", "fatal", "uncaught", "typeerror",
            "syntaxerror", "referenceerror", "rangeerror", "err!",
        ]
        let marked = lines.first { candidate in
            guard !isBanner(candidate), !isNoise(candidate) else { return false }
            let lowered = candidate.lowercased()
            return markers.contains(where: { lowered.hasPrefix($0) })
        }
        let line = marked ?? lines.last {
            !isBanner($0) && !isNoise($0)
        }
        guard let line else { return nil }
        return String(line.prefix(300))
    }

    nonisolated private static func runDitto(_ arguments: [String], domain: String, timeout: TimeInterval = 120) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        task.arguments = arguments
        let errorPipe = Pipe()
        task.standardOutput = FileHandle.nullDevice
        task.standardError = errorPipe.fileHandleForWriting
        try task.run()
        errorPipe.fileHandleForWriting.closeFile()

        let deadline = Date().addingTimeInterval(timeout)
        while task.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if task.isRunning {
            task.terminate()
            Thread.sleep(forTimeInterval: 0.2)
            if task.isRunning { kill(task.processIdentifier, SIGKILL) }
            throw NSError(domain: domain, code: 124,
                          userInfo: [NSLocalizedDescriptionKey: String(
                            format: NSLocalizedString("ditto timed out after %ds", comment: ""),
                            Int(timeout)
                          )])
        }
        guard task.terminationStatus == 0 else {
            let detail = String(data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw NSError(domain: domain, code: Int(task.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: String(
                            format: NSLocalizedString("ditto exited with status %d. %@", comment: ""),
                            task.terminationStatus,
                            detail
                          )])
        }
    }

    private func cleanUpIO() {
        let reader = outputReader
        let queue = outputReadQueue
        queue?.sync { reader?.readabilityHandler = nil }
        outputPipe?.fileHandleForWriting.closeFile()
        reader?.closeFile()
        outputReader = nil
        outputReadQueue = nil
        outputPipe = nil
        try? logHandle?.close()
        logHandle = nil
    }

    /// 写入日志前抹掉常见凭据形态（API key / Bearer token / Authorization 头），
    /// 避免 server.log 与诊断报告把密钥带出去。
    nonisolated static func redact(_ text: String) -> String {
        // Runs on every server output chunk, on the main actor. A single
        // lowercased scan decides whether the three regexes are needed at all;
        // ordinary log lines have none of these markers and skip them.
        let lowered = text.lowercased()
        guard lowered.contains("sk-") || lowered.contains("bearer") || lowered.contains("authorization") else {
            return text
        }
        var result = text
        // sk-xxx / Bearer xxx 形式的密钥
        result = result.replacingOccurrences(
            of: #"(?i)(sk-[A-Za-z0-9_\-]{8,})"#,
            with: "sk-***REDACTED***",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"(?i)(Bearer\s+)[A-Za-z0-9._\-]+"#,
            with: "$1***REDACTED***",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"(?i)(Authorization\s*[:=]\s*)[^\s,;]+"#,
            with: "$1***REDACTED***",
            options: .regularExpression
        )
        return result
    }

    nonisolated static func serverEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        dataDirectory: URL,
        executable: URL,
        projectDirectory: URL
    ) -> [String: String] {
        var environment = base
        environment["XDG_DATA_HOME"] = dataDirectory.path
        // Guard against inheriting a stale HTTP cache location from a shell.
        // Foundation's own requests are ephemeral; the managed server should
        // be too, so it cannot read a corrupt Cache.db on the next launch.
        environment["XDG_CACHE_HOME"] = dataDirectory.appendingPathComponent("cache").path
        // deveco CLI reads PWD for its working tree in addition to the real
        // cwd. The GUI app inherits PWD from whatever shell launched it, so
        // leaving it untouched can make tools run in a stale directory even
        // though posix_spawn already chdir'd correctly.
        environment["PWD"] = projectDirectory.path
        return cliEnvironment(base: environment, executable: executable)
    }

    /// Environment for running the deveco CLI itself (version probe, upgrade).
    /// `deveco` is a `#!/usr/bin/env node` script, so the Node.js directory and
    /// the CLI's own directory must be on PATH even when the app was started
    /// by Finder with launchd's minimal environment.
    nonisolated static func cliEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        executable: URL
    ) -> [String: String] {
        var environment = base
        var pathPrefix: [String] = [executable.deletingLastPathComponent().path]
        if let nodeDir = Self.resolveNodeDirectory() {
            pathPrefix.append(nodeDir)
        }
        environment["PATH"] = pathPrefix.joined(separator: ":")
            + ":" + (environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        return environment
    }

    private func appendLog(_ text: String) {
        let safe = Self.redact(text)
        // Unbounded string concatenation on a chatty server is a slow memory
        // leak that eventually stalls the main thread. Trim every append.
        logTail = String((logTail + safe).suffix(Self.maxLogTailCharacters))
        logHandle?.write(Data(safe.utf8))
    }

    /// Upper bound for the in-memory log tail mirrored from `server.log`.
    static let maxLogTailCharacters = 20_000

    /// One-clipboard support bundle: versions, paths, state, and the server
    /// log tail — enough to diagnose a report without asking follow-ups.
    /// Both path lookups can shell out, so they run off the main actor.
    func diagnosticsReport() async -> String {
        let devecoOverride = AppSettings.devecoPath
        let paths = await Task.detached(priority: .userInitiated) {
            let devecoPath = devecoOverride.isEmpty
                ? (Self.resolveDevecoExecutable()?.path ?? "not found")
                : devecoOverride
            return (deveco: devecoPath, node: Self.resolveNodeDirectory() ?? "not found")
        }.value
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return """
        DevEco Code Desktop \(version) (build \(build))
        macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)
        Server state: \(state.rawValue)
        Endpoint: \(state == .running ? candidateURL.absoluteString : "not running") (port \(port))
        Project: \(projectDirectory.path)
        deveco binary: \(paths.deveco)
        Node directory: \(paths.node)
        Data directory: \(Self.dataDirectory.path)
        Log file: \(Self.logFileURL.path)
        Last error: \(Self.redact(errorMessage ?? "none"))

        --- server log tail ---
        \(logTail.isEmpty ? "(empty)" : Self.redact(String(logTail.suffix(800))))
        """
    }

    // MARK: - Deveco executable discovery

    /// The log file the managed server writes to; exposed for Settings'
    /// "Reveal in Finder" action.
    nonisolated static var logFileURL: URL {
        URL(fileURLWithPath: applicationSupportDirectory().path)
            .appendingPathComponent("server.log")
    }

    /// The deveco data directory (XDG_DATA_HOME target) the server writes to.
    nonisolated static var dataDirectory: URL {
        URL(fileURLWithPath: applicationSupportDirectory().path)
            .appendingPathComponent("deveco-data", isDirectory: true)
    }

    /// Zips the deveco data directory (sessions DB, logs) to the given URL.
    nonisolated static func backupData(to destination: URL) throws {
        let dataDir = dataDirectory
        guard FileManager.default.fileExists(atPath: dataDir.path) else {
            throw NSError(domain: "backup", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: NSLocalizedString(
                            "Nothing to back up yet — the data folder does not exist.",
                            comment: ""
                          )])
        }
        try Self.runDitto(
            ["-c", "-k", "--sequesterRsrc", "--keepParent", dataDir.path, destination.path],
            domain: "backup"
        )
    }

    /// Replaces the deveco data directory with the contents of a backup zip.
    /// Stops the server first, then restarts it with the restored data.
    nonisolated static func restoreData(from archive: URL) throws {
        let support = Self.applicationSupportDirectory()
        let dataDir = support.appendingPathComponent("deveco-data", isDirectory: true)
        let staging = support.appendingPathComponent("restore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

        do {
            try Self.runDitto(["-x", "-k", archive.path, staging.path], domain: "restore")
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }

        // 归档含 deveco-data 目录（--keepParent），严格校验顶层条目，
        // 防止恶意/损坏归档把任意目录注入我们的数据目录。
        let contents = try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.isDirectoryKey])
        guard contents.count == 1,
              let restored = contents.first,
              (try? restored.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
              restored.lastPathComponent == "deveco-data" else {
            try? FileManager.default.removeItem(at: staging)
            throw NSError(domain: "restore", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: NSLocalizedString(
                            "Backup archive does not contain a single deveco-data folder.",
                            comment: ""
                          )])
        }

        // 原子替换：先把旧目录改名保留，新数据就位并验证后才删除备份。
        let backupURL = support.appendingPathComponent("deveco-data.pre-restore-\(UUID().uuidString)", isDirectory: true)
        var didRenameOld = false
        do {
            if FileManager.default.fileExists(atPath: dataDir.path) {
                try FileManager.default.moveItem(at: dataDir, to: backupURL)
                didRenameOld = true
            }
            do {
                try FileManager.default.moveItem(at: restored, to: dataDir)
            } catch {
                // 新数据移动失败，立刻恢复旧数据。
                if didRenameOld {
                    try? FileManager.default.moveItem(at: backupURL, to: dataDir)
                }
                try? FileManager.default.removeItem(at: staging)
                throw error
            }
            // 新数据已就位；保留旧目录作为回滚副本，等下一次成功启动再清理。
            try? FileManager.default.removeItem(at: staging)
            UserDefaults.standard.set(backupURL.path, forKey: "pendingRestoreBackup")
        } catch {
            if didRenameOld && !FileManager.default.fileExists(atPath: dataDir.path) {
                try? FileManager.default.moveItem(at: backupURL, to: dataDir)
            }
            throw error
        }
    }

    /// 服务健康后清理由 restoreData 保留的旧数据备份。
    func clearPendingRestoreBackupIfNeeded() {
        guard let path = UserDefaults.standard.string(forKey: "pendingRestoreBackup"),
              state == .running else { return }
        let url = URL(fileURLWithPath: path)
        if url.path.hasPrefix(Self.applicationSupportDirectory().path) {
            try? FileManager.default.removeItem(at: url)
        }
        UserDefaults.standard.removeObject(forKey: "pendingRestoreBackup")
    }

    nonisolated static func resolveDevecoExecutable() -> URL? {
        let override = AppSettings.devecoPath
        if !override.isEmpty, FileManager.default.isExecutableFile(atPath: override) {
            return URL(fileURLWithPath: override)
        }

        // Keep auto-detection in its own key. Writing it into the override key
        // made the Settings field look manually configured and silently
        // replace a stale user choice.
        if let detected = UserDefaults.standard.string(forKey: AppSettings.Keys.devecoPathDetected),
           FileManager.default.isExecutableFile(atPath: detected) {
            return URL(fileURLWithPath: detected)
        }

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.npm-global/bin/deveco",
            "\(home)/.local/bin/deveco",
            "\(home)/bin/deveco",
            "/opt/homebrew/bin/deveco",
            "/usr/local/bin/deveco",
            "/usr/bin/deveco",
        ]
        if let match = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            UserDefaults.standard.set(match, forKey: AppSettings.Keys.devecoPathDetected)
            return URL(fileURLWithPath: match)
        }

        // 从当前进程继承的 PATH 里查找（不加载 .zshrc/.zprofile）。
        // 使用登录 shell（-l）会执行用户启动脚本中的任意代码，GUI 应用不该这样做。
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "command -v deveco"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard let path = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !path.isEmpty, !path.contains("\n"),
            FileManager.default.isExecutableFile(atPath: path) else { return nil }
        UserDefaults.standard.set(path, forKey: AppSettings.Keys.devecoPathDetected)
        return URL(fileURLWithPath: path)
    }

    /// Directory containing the Node.js runtime deveco needs at runtime.
    /// A manual override and the auto-detected result use separate keys.
    nonisolated static func resolveNodeDirectory() -> String? {
        let defaults = UserDefaults.standard
        let override = defaults.string(forKey: AppSettings.Keys.nodePath) ?? ""
        if !override.isEmpty, FileManager.default.isExecutableFile(atPath: override) {
            return (override as NSString).deletingLastPathComponent
        }
        if let detected = defaults.string(forKey: AppSettings.Keys.nodePathDetected),
           FileManager.default.isExecutableFile(atPath: detected) {
            return (detected as NSString).deletingLastPathComponent
        }

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidateFiles: [String] = []

        // User-local versioned installs: ~/opt/node-v*/bin, ~/.nvm/versions/node/*/bin
        for base in ["\(home)/opt", "\(home)/.nvm/versions/node"] {
            if let entries = try? FileManager.default.contentsOfDirectory(atPath: base) {
                for entry in entries.sorted(by: >) where entry.hasPrefix("node-v") {
                    candidateFiles.append("\(base)/\(entry)/bin/node")
                }
            }
        }
        candidateFiles.append(contentsOf: [
            "\(home)/.local/bin/node",
            "\(home)/.npm-global/bin/node",
            "/opt/homebrew/bin/node",
            "/usr/local/bin/node",
            "/usr/bin/node",
        ])
        if let match = candidateFiles.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            defaults.set(match, forKey: AppSettings.Keys.nodePathDetected)
            return (match as NSString).deletingLastPathComponent
        }

        // Fall back to a plain sh PATH lookup (no profile scripts), then cache.
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "command -v node"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard let path = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !path.isEmpty, !path.contains("\n"),
            FileManager.default.isExecutableFile(atPath: path) else { return nil }
        defaults.set(path, forKey: AppSettings.Keys.nodePathDetected)
        return (path as NSString).deletingLastPathComponent
    }

    /// Accepts deveco's product agreement non-interactively
    /// (`deveco auth consent --accept`). deveco blocks all model calls until
    /// this is done, and fresh data directories start unaccepted.
    nonisolated static func acceptProductAgreement() -> Bool {
        guard let executable = resolveDevecoExecutable() else { return false }
        let task = Process()
        task.executableURL = executable
        task.arguments = ["auth", "consent", "--accept"]
        // 必须与 deveco serve 使用同一个数据目录；否则接受状态写进默认
        // XDG 路径，服务端仍报告未同意。
        task.environment = serverEnvironment(
            dataDirectory: dataDirectory,
            executable: executable,
            projectDirectory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        )
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
        } catch {
            return false
        }
        task.waitUntilExit()
        return task.terminationStatus == 0
    }

    // MARK: - Port selection

    nonisolated static func firstFreePort(from start: UInt16) -> UInt16? {
        guard start <= 65_535 else { return nil }
        for candidate in start...65_535 {
            if isPortFree(candidate) { return candidate }
        }
        return nil
    }

    nonisolated private static func isPortFree(_ port: UInt16) -> Bool {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else { return false }
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(descriptor, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return bound == 0
    }

    // MARK: - Orphan reaping

    /// The pid (== process group id) of the server this app launched last.
    /// Written on spawn so a crash / force-quit can be cleaned up next launch
    /// instead of leaving a `deveco serve` behind on a stale port.
    nonisolated private static var pidFileURL: URL {
        applicationSupportDirectory().appendingPathComponent("server.pid")
    }

    nonisolated static func writePIDFile(_ pid: pid_t?) {
        let url = pidFileURL
        guard let pid else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try? String(pid).write(to: url, atomically: true, encoding: .utf8)
    }

    /// Terminates a server group left over from a previous run that never got
    /// a clean `applicationWillTerminate`. Skipped when the user opted to keep
    /// the server running between launches.
    nonisolated static func reapOrphanedServer() {
        guard AppSettings.quitBehavior == .stopServer else { return }
        guard let text = try? String(contentsOf: pidFileURL, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 1 else {
            writePIDFile(nil)
            return
        }
        writePIDFile(nil)
        guard kill(pid, 0) == 0 || errno == EPERM else { return }
        // Guard against pid reuse: only signal a process that is really the
        // deveco server, never an unrelated app that inherited the number.
        guard processLooksLikeDeveco(pid) else { return }
        _ = kill(-pid, SIGTERM)
        for _ in 0..<20 {
            usleep(50_000)
            if kill(-pid, 0) != 0 { return }
        }
        _ = kill(-pid, SIGKILL)
    }

    nonisolated private static func processLooksLikeDeveco(_ pid: pid_t) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-p", String(pid), "-o", "command="]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
        } catch {
            return false
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let command = String(data: data, encoding: .utf8) ?? ""
        return command.contains("deveco") && command.contains("serve")
    }

    nonisolated private static func applicationSupportDirectory() -> URL {
        SupportPaths.applicationSupportDirectory
    }
}

/// Filesystem locations shared by the launch path, the log writer and the
/// Settings pane.
enum SupportPaths {
    /// Resolved once: the path never changes while the app runs, and
    /// `ServerManager` reaches it from `pidFileURL` / `logFileURL` /
    /// `dataDirectory`, which the launch path and every log chunk hit. Running
    /// `createDirectory` on each access was pure syscall overhead.
    static let applicationSupportDirectory: URL = {
        // The user-domain list is documented to contain at most one entry, but
        // an empty list would crash here — and this runs from launch, backup
        // and restore paths. Fall back to the home-relative location.
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        let directory = base.appendingPathComponent("DevEcoCodeDesktop", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }()
}

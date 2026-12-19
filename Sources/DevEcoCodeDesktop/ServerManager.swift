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
        // The cancelled sequence must not be able to release the gate even if
        // it had a token from an earlier `begin()`. Keep advancing on finish
        // so a later `begin()` issues a fresh one.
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

/// Pure state machine for a restart that callers need to await. A running
/// server seen before the restart has torn down is the *old* process and must
/// not satisfy the wait.
struct RestartWaitState {
    private(set) var hasObservedStop = false
    private(set) var hasObservedStart = false
    private(set) var isFinished = false

    mutating func observe(state: ServerRestartState) {
        guard !isFinished else { return }
        switch state {
        case .stopped, .starting:
            hasObservedStop = true
            if state == .starting { hasObservedStart = true }
        case .running:
            if hasObservedStop { isFinished = true }
        case .failed:
            // A failed boot is terminal only after we have seen the new
            // launch begin. Without that guard, an old `.failed` state from
            // before the restart can make the waiter return immediately.
            if hasObservedStart { isFinished = true }
        }
    }
}

enum ServerRestartState {
    case stopped, starting, running, failed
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

    /// Result of the launch-time "is the deveco CLI installed?" preflight.
    /// Runs independently of the auto-start setting so the user is told to
    /// install the required runtime on entry, not only after a failed boot.
    enum CLIAvailability: Equatable {
        case unknown
        case installed(URL)
        case missing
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
    /// Full tail mirrored from `server.log`. Deliberately not `@Published`:
    /// `deveco serve` can log many chunks per second, and publishing each one
    /// re-evaluated every view that observes ServerManager (sidebar, composer,
    /// status strip) even when the log sheet was closed.
    private(set) var logTail = ""
    /// Throttled copy published only while the log viewer is on screen.
    @Published private(set) var logSnapshot = ""
    @Published var errorMessage: String?
    @Published private(set) var failureReason: FailureReason?
    /// Whether the deveco CLI is installed, from the launch-time preflight.
    @Published private(set) var cliAvailability: CLIAvailability = .unknown
    @Published private(set) var serverVersion: String?
    /// True while a backup/restore data transfer holds the lifecycle gate.
    /// A `start()` racing the restore's directory swap would recreate an
    /// empty `deveco-data/` and make the restore fail (with the old data
    /// orphaned as an unreferenced `deveco-data.pre-restore-*` folder).
    @Published private(set) var isRestoringData = false

    /// Called by the Settings restore flow for the whole stop → swap → boot
    /// window; `start()` refuses to boot while it is held. Balanced so two
    /// overlapping transfers cannot release the gate for each other.
    private var dataTransferDepth = 0

    func beginDataTransfer() {
        dataTransferDepth += 1
        isRestoringData = true
    }

    func endDataTransfer() {
        guard dataTransferDepth > 0 else {
            isRestoringData = false
            return
        }
        dataTransferDepth -= 1
        isRestoringData = dataTransferDepth > 0
    }

    /// Proactively checks whether the deveco CLI is installed, independently of
    /// the auto-start setting and before any start attempt. Resolution can
    /// shell out (`/bin/sh -c "command -v deveco"`), so it runs off the main
    /// actor; `resolve` is injectable for tests.
    func checkCLIInstallation(
        resolve: @Sendable @escaping () -> URL? = { ServerManager.resolveDevecoExecutable() }
    ) {
        guard !cliCheckInFlight else { return }
        cliCheckInFlight = true
        Task { @MainActor [weak self] in
            let url = await Task.detached(priority: .utility) { resolve() }.value
            guard let self else { return }
            self.cliCheckInFlight = false
            self.cliAvailability = url.map { .installed($0) } ?? .missing
        }
    }

    /// True when the CLI setup prompt should be shown: the preflight found no
    /// CLI, or a start attempt failed specifically because it was missing.
    /// Suppressed while the server is running or starting — an adopted
    /// keep-alive process can be alive even if a fresh PATH lookup fails.
    var needsCLISetup: Bool {
        if state == .running || state == .starting { return false }
        if failureReason == .devecoMissing { return true }
        if case .missing = cliAvailability { return true }
        return false
    }

    private var cliCheckInFlight = false

    /// Test seam: set the preflight result without shelling out.
    func setCLIAvailabilityForTesting(_ value: CLIAvailability) { cliAvailability = value }

    /// Test seam for chained-termination ordering without launching a server.
    func setTerminationTaskForTesting(_ task: Task<Void, Never>?) {
        terminationTaskCompleting = task
    }

    func waitForPreviousTerminationForTesting() async {
        await terminationTaskCompleting?.value
    }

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
    /// The detached process-group reaper from the last `stop()`. A later stop
    /// waits for it before signalling the next group so two reapers cannot
    /// race on `waitpid` or leave a child holding the port/data directory.
    private var terminationTaskCompleting: Task<Void, Never>?
    /// Identity of the current `terminationTaskCompleting`, so a stale waiter
    /// cannot clear the property after a newer stop replaced the task.
    private var terminationToken = 0

    /// Registers a detached reaper and clears the reference once it finishes,
    /// unless a newer reaper replaced it first. Bumping the token here also
    /// covers crash reapers, not just `stop()`.
    private func trackTerminationTask(_ task: Task<Void, Never>) {
        terminationToken &+= 1
        let token = terminationToken
        terminationTaskCompleting = task
        Task { @MainActor [weak self] in
            await task.value
            guard let self, self.terminationToken == token,
                  self.terminationTaskCompleting != nil else { return }
            self.terminationTaskCompleting = nil
        }
    }
    private var startupActivity: NSObjectProtocol?
    /// Held from `launchServer` entry until immediately before spawning the
    /// child, so another instance cannot grab the port during log/data setup.
    private var portReservation: Int32 = -1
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
        guard !startupInFlight, !restartGate.inFlight, !isRestoringData else { return }
        // When the user asked to keep the server between launches, reusing the
        // surviving process is the only safe option: booting a second instance
        // against the same XDG_DATA_HOME risks DB/log corruption. Health is
        // probed before adoption so a stale PID record falls back to a fresh
        // launch.
        if AppSettings.quitBehavior == .keepRunning, let record = Self.readPIDRecord(),
           Self.isProcessAlive(record.pid),
           Self.processLooksLikeDeveco(record.pid) {
            port = record.port
            state = .starting
            // Claim the startup slot for the probe: a second start() would
            // otherwise launch a competing probe, and one of them could fall
            // through to startFresh() while the other is adopting.
            startupInFlight = true
            // Snapshot the generation before the probe yields: a Stop or a
            // project switch during the health check bumps it, and adopting (or
            // cold-booting) afterwards would resurrect a server the user just
            // asked to shut down.
            let generation = launchGeneration
            Task { [weak self] in
                guard let self else { return }
                let healthy = await self.probeHealth()
                guard generation == self.launchGeneration, self.state == .starting else {
                    // teardown() already cleared the flag when it bumped the
                    // generation; only clear it if this probe still owns the
                    // launch.
                    if generation == self.launchGeneration { self.startupInFlight = false }
                    return
                }
                if healthy {
                    self.startupInFlight = false
                    // Record the adopted process so Stop can actually kill it
                    // and a later crash is detected. Without this the UI kept
                    // reporting `running` for a dead endpoint, and Stop only
                    // repainted the state while the process kept holding the
                    // port.
                    self.adopt(pid: record.pid)
                    self.markRunning()
                    return
                }
                // The PID was real but the service is no longer answering.
                // It may simply still be booting or wedged, but it still owns
                // the data directory: starting a second server on another
                // port would put two processes on the same XDG_DATA_HOME.
                // Terminate the stale process first, then boot fresh.
                let stale = ProcessGroupLauncher.Launched(adopting: record.pid)
                stale.terminate(gracePeriod: 0)
                var exited = await Task.detached(priority: .userInitiated) {
                    stale.waitUntilExit(timeout: 3)
                }.value
                if !exited {
                    stale.forceKill()
                    exited = await Task.detached(priority: .userInitiated) {
                        stale.waitUntilExit(timeout: 1)
                    }.value
                }
                guard generation == self.launchGeneration, self.state == .starting else {
                    if generation == self.launchGeneration { self.startupInFlight = false }
                    return
                }
                self.startupInFlight = false
                self.startFresh()
            }
            return
        }
        startFresh()
    }

    /// Boots a new server process after adoption was not possible.
    private func startFresh() {
        guard !startupInFlight, !restartGate.inFlight, !isRestoringData, serverProcess == nil else { return }
        // A plain Stop may still be waiting out its grace period or SIGKILL in
        // a detached reaper. Booting now would put a second server on the same
        // data directory. Wait for the old process group before starting.
        if let pendingTermination = terminationTaskCompleting {
            let token = terminationToken
            let generation = launchGeneration
            startupInFlight = true
            state = .starting
            errorMessage = nil
            failureReason = nil
            Task { @MainActor [weak self] in
                await pendingTermination.value
                guard let self, generation == self.launchGeneration else { return }
                if self.terminationToken == token {
                    self.terminationTaskCompleting = nil
                }
                self.startupInFlight = false
                self.startFresh()
            }
            return
        }
        beginStartupActivity()
        launchGeneration += 1
        let generation = launchGeneration
        state = .starting
        errorMessage = nil
        failureReason = nil
        logTail = ""
        logSnapshot = ""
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
        releasePortReservation()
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
            // A successful plan proves the CLI resolved; retire any stale
            // "missing" verdict from an earlier preflight so the setup prompt
            // hides once the server can actually start.
            cliAvailability = .installed(ready.executable)
        case .devecoMissing:
            // GUI apps are launched by launchd with a minimal PATH, so
            // `env deveco` does not work; the binary is resolved explicitly.
            state = .failed
            failureReason = .devecoMissing
            cliAvailability = .missing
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
        // Hold a bound socket from here until the child is spawned. The port
        // was probed in a detached task; another instance could otherwise grab
        // it during directory setup and the actor hop back to launch.
        guard let reservation = Self.bindPort(port) else {
            state = .failed
            failureReason = .noFreePort
            errorMessage = NSLocalizedString("No free local port available to start deveco serve.", comment: "")
            endStartupActivity()
            return
        }
        portReservation = reservation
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
            // Release the reservation only now: the child binds this same
            // port, so it must be free at the moment of spawn.
            releasePortReservation()
            launched = try ProcessGroupLauncher.launch(config)
            serverProcess = launched
            Self.writePIDFile(launched.pid, port: port)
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
        // Tag every chunk with this launch's generation. A chunk already queued
        // on the main actor when the server is stopped/restarted would
        // otherwise be appended to the *new* run's log file and tail,
        // mislabelling crash diagnostics. Stale generations are dropped.
        let logGeneration = generation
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
                Task { @MainActor [weak self] in
                    guard let self, logGeneration == self.launchGeneration else { return }
                    self.appendLog(text)
                }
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
        // Capture the monitor before teardown nils it: its loop calls
        // `waitpid` on the same leader PID, and the detached reaper below also
        // calls `waitpid`. Two concurrent reapers on one child is a race (one
        // gets ECHILD); the reaper waits for the monitor to actually exit
        // first so only one reaper runs at a time.
        let monitor = monitorTask
        let previousTerminationTask = terminationTaskCompleting
        // Keep the PID record until the group is confirmed gone. Deleting it
        // up front (as this used to) meant a force-quit inside the 1.5s grace
        // period left a surviving orphan that `reapOrphanedServer` could no
        // longer find on the next launch.
        guard let launched = teardown(clearPIDFile: false) else {
            // Keep an older reaper reachable so a later Start waits for it.
            if let previousTerminationTask {
                terminationTaskCompleting = previousTerminationTask
            }
            Self.clearStalePIDRecord()
            return
        }
        // 终止整个进程组（deveco 启动器 + Node 服务），避免孤儿进程占端口。
        launched.terminate()
        // `waitUntilExit` reaps the leader and waits for the whole process
        // group, including a Node child that outlives the deveco launcher.
        // Clearing the PID record here prevents a later escalation from
        // silently leaving a live orphan that no launch can discover.
        let terminationTask = Task.detached(priority: .utility) {
            // Let the monitor loop finish first (cancelled in teardown) so it
            // does not race us on the same pid.
            await monitor?.value
            await previousTerminationTask?.value
            if launched.waitUntilExit(timeout: 3) {
                ServerManager.clearPIDFile(ifMatching: launched.pid)
            } else {
                launched.forceKill()
                if launched.waitUntilExit(timeout: 1) {
                    ServerManager.clearPIDFile(ifMatching: launched.pid)
                }
            }
        }
        trackTerminationTask(terminationTask)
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

    /// Provider credentials are read when `deveco` processes start, so a
    /// sign-in only becomes visible to `/api/model` after a full restart.
    /// Returns only after the *new* process is healthy (or the restart was
    /// cancelled/failed), never on the old process's pre-existing `.running`.
    func restartForProviderRefresh(timeout: TimeInterval = 20) async -> Bool {
        guard let token = restartGate.begin() else { return false }
        let restartTask = Task { @MainActor [weak self] in
            await self?.restartAfterStop(token: token)
        }
        let deadline = Date().addingTimeInterval(timeout)
        var wait = RestartWaitState()
        while Date() < deadline {
            if Task.isCancelled {
                restartTask.cancel()
                return false
            }
            // `restartAfterStop` calls `restartGate.finish(token)` and then
            // `start()` in the same main-actor turn, so by the time the new
            // process reaches `.running` the gate is already released. Check
            // the success state *before* gating on ownership, otherwise a
            // successful restart is misread as cancelled and the documented
            // "returns after the new process is healthy" contract is broken.
            let owns = restartGate.owns(token)
            if serverStateMatchesRestart(state, wait: wait, gateOwnsToken: owns) {
                return true
            }
            wait.observe(state: restartWaitState(from: state))
            // `.failed` after a teardown is terminal; a successful `.running`
            // was already returned above.
            if wait.isFinished { return false }
            // Gate released but the server is not `.starting`: the restart was
            // cancelled/failed (or the user stopped it), so stop waiting.
            if !owns && state != .starting { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        restartTask.cancel()
        return false
    }

    private func restartWaitState(from state: State) -> ServerRestartState {
        switch state {
        case .stopped: return .stopped
        case .starting: return .starting
        case .running: return .running
        case .failed: return .failed
        }
    }

    private func serverStateMatchesRestart(
        _ state: State,
        wait: RestartWaitState,
        gateOwnsToken: Bool
    ) -> Bool {
        switch state {
        case .running:
            // Once the gate is released, `start()` has run for this restart.
            // Before that, require an observed teardown so the old process's
            // pre-existing `.running` cannot pass.
            return !gateOwnsToken || wait.hasObservedStop
        case .stopped, .starting, .failed: return false
        }
    }

    /// Shared body of the project-switch / failed-boot retry sequences: stop
    /// completely, then boot again — unless a stop, quit or data restore
    /// superseded this restart while it was waiting for the old process group.
    private func restartAfterStop(token: UInt64) async {
        // The restart itself tears the server down, so this teardown must not
        // cancel the token it is running under.
        let stopped = await stopAndWait(cancelRestart: false)
        // `stopAndWait` has its own reaper, but a provider-refresh restart can
        // follow a plain `stop()` whose detached reaper is still finishing.
        // Let it complete before launching on the same port/data directory.
        await terminationTaskCompleting?.value
        guard stopped else {
            if restartGate.finish(token) {
                state = .failed
                errorMessage = NSLocalizedString(
                    "The server did not stop, so it was not restarted.",
                    comment: "restart aborted because the old process is still alive"
                )
            }
            return
        }
        guard restartGate.finish(token) else { return }
        start()
    }

    /// Stops the server and waits until its whole process group has exited.
    /// Restoring data must not race a still-running server that holds the
    /// data directory open.
    @discardableResult
    func stopAndWait(timeout: TimeInterval = 5, cancelRestart: Bool = true) async -> Bool {
        // Same rule as `stop()`: the PID record must outlive a failed
        // termination, otherwise a surviving orphan becomes unreachable.
        // Capture the monitor before teardown nils it: its loop `waitpid`s
        // the same leader PID, and the reaper below must not race it.
        let monitor = monitorTask
        let previousTerminationTask = terminationTaskCompleting
        guard let launched = teardown(clearPIDFile: false, cancelRestart: cancelRestart) else {
            // No live server in `serverProcess`, but a prior `stop()` reaper
            // may still be killing its process group.
            if let previousTerminationTask {
                await previousTerminationTask.value
            }
            // `serverProcess` can be nil while a recorded server is still
            // alive (an adoption probe, a prior app run, or a reaper that hit
            // its timeout). Stop that recorded process before reporting
            // success; otherwise backup/restore would swap a live data dir.
            let stopped = await Task.detached(priority: .userInitiated) {
                ServerManager.stopRecordedServerIfAlive(timeout: timeout)
            }.value
            if !stopped {
                state = .failed
                errorMessage = NSLocalizedString(
                    "The server did not stop.",
                    comment: "stop failed before restart or data transfer"
                )
            }
            return stopped
        }
        launched.terminate(gracePeriod: 0)
        var exited = await Task.detached(priority: .userInitiated) {
            // Let the monitor loop finish (cancelled in teardown) so only one
            // reaper runs at a time — same fix `stop()` already got.
            await monitor?.value
            await previousTerminationTask?.value
            return launched.waitUntilExit(timeout: timeout)
        }.value
        if !exited {
            launched.forceKill()
            exited = await Task.detached(priority: .userInitiated) {
                launched.waitUntilExit(timeout: 1)
            }.value
        }
        if exited {
            // Only drop the record this process owns: a restart can boot a new
            // server while this wait is still in flight, and wiping its record
            // would make the new process invisible to adoption/reaping.
            Self.clearPIDFile(ifMatching: launched.pid)
        } else {
            // `teardown` optimistically marks the server stopped. If the
            // process is still alive, leaving `.stopped` would let the UI
            // claim it is safe to start another server or swap its data dir.
            state = .failed
            errorMessage = NSLocalizedString(
                "The server did not stop.",
                comment: "stop failed before restart or data transfer"
            )
        }
        return exited
    }

    nonisolated private static func stopRecordedServerIfAlive(timeout: TimeInterval) -> Bool {
        guard let record = readPIDRecord() else { return true }
        guard isProcessAlive(record.pid) else {
            clearPIDFile(ifMatching: record.pid)
            return true
        }
        guard processLooksLikeDeveco(record.pid) else {
            // The PID now belongs to an unrelated process; drop the stale
            // record instead of signalling it.
            clearPIDFile(ifMatching: record.pid)
            return true
        }
        let launched = ProcessGroupLauncher.Launched(adopting: record.pid)
        launched.terminate(gracePeriod: 0)
        var exited = launched.waitUntilExit(timeout: timeout)
        if !exited {
            launched.forceKill()
            exited = launched.waitUntilExit(timeout: 1)
        }
        if exited {
            clearPIDFile(ifMatching: record.pid)
        }
        return exited
    }

    /// Synchronous shutdown for `applicationWillTerminate`. The old `stop()`
    /// only scheduled a SIGKILL 1.5s later on a global queue; that closure
    /// died with the app, and the PID file was already deleted, so the next
    /// launch could not reap the surviving `deveco serve`.
    func stopForTermination(timeout: TimeInterval = 2) {
        guard let launched = teardown(clearPIDFile: false) else {
            Self.clearStalePIDRecord()
            return
        }
        launched.terminate(gracePeriod: 0)
        var exited = launched.waitUntilExit(timeout: timeout)
        if !exited {
            launched.forceKill()
            exited = launched.waitUntilExit(timeout: 1)
        }
        if exited {
            Self.clearPIDFile(ifMatching: launched.pid)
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
        terminationTaskCompleting = nil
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

    nonisolated static func isProcessAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    /// Takes ownership of a `deveco serve` that survived the previous launch.
    ///
    /// It is not our child, so `waitpid` cannot observe it — liveness is polled
    /// instead, and `ProcessGroupLauncher.Launched` signals it by PID rather
    /// than by process group. Recording it also means Stop can genuinely end
    /// it instead of only repainting the UI.
    private func adopt(pid: pid_t) {
        let launched = ProcessGroupLauncher.Launched(adopting: pid)
        serverProcess = launched
        monitorTask?.cancel()
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                guard !Self.isProcessAlive(pid) else { continue }
                await MainActor.run { self.handleTermination(expectedPID: pid) }
                return
            }
        }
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
                // markRunning() already kicks off the single version probe.
                markRunning()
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
    ///
    /// Only a *starting* run is rescued here. A `.failed` state (including
    /// `.unhealthy`) keeps its diagnosis: letting one lucky 200 flip a
    /// half-dead/unhealthy process back to "running" hid the real failure and
    /// made the status flap. The user restarts explicitly from a failure.
    func recheckHealthIfNeeded() {
        guard state == .starting else { return }
        guard let launched = serverProcess, isServerAlive(launched) else { return }
        Task { [weak self] in
            guard let self else { return }
            let healthy = await self.probeHealth()
            guard healthy, self.state == .starting else { return }
            // A stop/start while the probe was in flight must not mark the
            // replacement process as running.
            guard self.serverProcess?.pid == launched.pid else { return }
            self.markRunning()
        }
    }

    /// Internal so tests can pin the P2-6 rule (never revive `.failed`).
    func markRunning() {
        // 只有启动中才能置为 running，防止失败态被一次侥幸的 200 翻回运行。
        guard state == .starting else { return }
        Log.server.info("health check passed — server ready")
        state = .running
        errorMessage = nil
        failureReason = nil
        endStartupActivity()
        if UserDefaults.standard.string(forKey: "pendingRestoreBackup") != nil {
            // Keep the rollback copy through the first healthy start after a
            // restore: the user has not yet had a chance to try the restored
            // data. The next healthy start proves it survived a real session
            // and allows the copy to be pruned.
            if UserDefaults.standard.bool(forKey: "restoreBackupRestoredServerUsed") {
                clearPendingRestoreBackupIfNeeded()
            } else {
                UserDefaults.standard.set(true, forKey: "restoreBackupRestoredServerUsed")
            }
        }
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
        guard let launched = serverProcess, launched.pid == expectedPID else { return }
        // The monitor only reaps the leader. A Node child in the same process
        // group can outlive an unexpected leader crash; once `serverProcess`
        // is nil, neither `stop()` nor `reapOrphanedServer()` can find the
        // group again, so a lingering child would keep holding the port and
        // the data directory while a fresh server starts over it. Signal the
        // whole group before dropping the handle.
        serverProcess = nil
        monitorTask?.cancel()
        monitorTask = nil
        cleanUpIO()
        endStartupActivity()
        state = .failed
        failureReason = .exited
        // The leader is already gone and `waitUntilExit` polls the process
        // group for up to one second. Doing that here used to block the main
        // actor exactly when the UI needed to present the failure. Keep the
        // PID record until the detached reaper confirms the group is gone.
        let terminationTask = Task.detached(priority: .utility) {
            launched.forceKill()
            if launched.waitUntilExit(timeout: 1) {
                ServerManager.clearPIDFile(ifMatching: launched.pid)
            }
        }
        trackTerminationTask(terminationTask)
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
            // Reap the killed helper before returning so it cannot keep
            // writing into the staging directory after restore reports failure.
            task.waitUntilExit()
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
        let markers = ["sk-", "bearer", "authorization", "api-key", "apikey", "password", "secret", "token"]
        guard markers.contains(where: { lowered.contains($0) }) else { return text }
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
        // Header / env-var / CLI forms: X-API-Key: ..., PASSWORD=...,
        // mysql -psecret, AWS_SECRET_ACCESS_KEY=...
        result = result.replacingOccurrences(
            of: #"(?i)(x-api-key\s*[:=]\s*)[^\s,;]+"#,
            with: "$1***REDACTED***",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"(?i)([A-Z_]*(SECRET|PASSWORD|TOKEN|API_KEY)[A-Z_]*\s*=\s*)[^\s,;]+"#,
            with: "$1***REDACTED***",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"(?i)(-p)([^\s]+)"#,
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
        publishLogIfVisible()
    }

    /// Upper bound for the in-memory log tail mirrored from `server.log`.
    static let maxLogTailCharacters = 20_000

    private static let logPublishInterval: TimeInterval = 0.5
    private var logViewerVisible = false
    private var lastLogPublish = Date.distantPast
    private var logPublishTask: Task<Void, Never>?

    /// The log sheet owns the only view that needs live tail updates.
    func beginLogViewer() {
        logViewerVisible = true
        lastLogPublish = Date()
        logSnapshot = logTail
    }

    func endLogViewer() {
        logViewerVisible = false
        logPublishTask?.cancel()
        logPublishTask = nil
    }

    private func publishLogIfVisible() {
        guard logViewerVisible else { return }
        let now = Date()
        if now.timeIntervalSince(lastLogPublish) >= Self.logPublishInterval {
            lastLogPublish = now
            logSnapshot = logTail
            return
        }
        guard logPublishTask == nil else { return }
        logPublishTask = Task { [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(Self.logPublishInterval * 1_000_000_000)
            )
            guard let self else { return }
            guard self.logViewerVisible else {
                self.logPublishTask = nil
                return
            }
            self.lastLogPublish = Date()
            self.logSnapshot = self.logTail
            self.logPublishTask = nil
        }
    }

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
                // 新数据移动失败，立刻恢复旧数据。若失败原因是启动竞态重建了
                // 一个空的 deveco-data 目录（restoreInFlight 之外仍有极小
                // 窗口），先移走这个空目录再回滚；只有目录为空时才允许删除，
                // 防止误删真实数据。
                if didRenameOld {
                    if FileManager.default.fileExists(atPath: dataDir.path),
                       (try? FileManager.default.contentsOfDirectory(atPath: dataDir.path))?.isEmpty == true {
                        try? FileManager.default.removeItem(at: dataDir)
                    }
                    try? FileManager.default.moveItem(at: backupURL, to: dataDir)
                }
                try? FileManager.default.removeItem(at: staging)
                throw error
            }
            // 新数据已就位；保留旧目录作为回滚副本，等下一次成功启动再清理。
            try? FileManager.default.removeItem(at: staging)
            Self.discardPreviousRestoreBackup()
            UserDefaults.standard.set(backupURL.path, forKey: "pendingRestoreBackup")
            // The copy above must survive this restore's first healthy start.
            // `markRunning()` reads this flag: true means "the user already used
            // the restored server, the rollback copy can go". Leaving it set
            // from an earlier restore deleted the new copy on the very first
            // boot — exactly when a bad archive is most likely to be noticed.
            UserDefaults.standard.set(false, forKey: "restoreBackupRestoredServerUsed")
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
        // The old directory is a rollback copy. Keep it until the user has
        // actually used the restored server (a stop/restart without using it
        // is not evidence that the restore was sound). If it was used, drop
        // both the copy and its markers now; otherwise leave both for the
        // next healthy start, when they can be pruned safely.
        guard UserDefaults.standard.bool(forKey: "restoreBackupRestoredServerUsed") else { return }
        let url = URL(fileURLWithPath: path)
        if Self.isInsideSupportDirectory(url) {
            try? FileManager.default.removeItem(at: url)
        }
        UserDefaults.standard.removeObject(forKey: "pendingRestoreBackup")
        UserDefaults.standard.removeObject(forKey: "restoreBackupRestoredServerUsed")
    }

    /// Drops the rollback copy left behind by an earlier restore. Restoring a
    /// second archive without the first copy having been pruned used to orphan
    /// it: `pendingRestoreBackup` was overwritten, so nothing could ever find
    /// that directory again and a full data directory stayed on disk for good.
    nonisolated private static func discardPreviousRestoreBackup() {
        guard let path = UserDefaults.standard.string(forKey: "pendingRestoreBackup") else { return }
        let url = URL(fileURLWithPath: path)
        if isInsideSupportDirectory(url) {
            try? FileManager.default.removeItem(at: url)
        }
        UserDefaults.standard.removeObject(forKey: "pendingRestoreBackup")
        UserDefaults.standard.removeObject(forKey: "restoreBackupRestoredServerUsed")
    }

    /// Guards a recursive `removeItem`. A plain `hasPrefix` also accepts a
    /// sibling whose name merely starts with ours (`…/DevEcoCodeDesktop-old`),
    /// so compare on a path-component boundary.
    nonisolated static func isInsideSupportDirectory(_ url: URL) -> Bool {
        let root = applicationSupportDirectory().standardizedFileURL.path
        let path = url.standardizedFileURL.path
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return path == root || path.hasPrefix(prefix)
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
        var candidates = versionedBinaryCandidates(
            home: home,
            binary: "deveco",
            optPrefix: "node-v",
            nvmPrefix: "v"
        )
        candidates.append(contentsOf: [
            "\(home)/.npm-global/bin/deveco",
            "\(home)/.local/bin/deveco",
            "\(home)/bin/deveco",
            "\(home)/.volta/bin/deveco",
            "\(home)/Library/pnpm/deveco",
            "/opt/homebrew/bin/deveco",
            "/usr/local/bin/deveco",
            "/usr/bin/deveco",
        ])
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

    /// Versioned installs use different directory names: `~/opt/node-v20.11.0`,
    /// `~/.nvm/versions/node/v20.11.0`, `~/.fnm/node-versions/v20.11.0`, and
    /// Volta shims. String sorting puts `v9` above `v20`, so compare numeric
    /// components and prefer the newest installed runtime.
    nonisolated static func versionedBinaryCandidates(
        home: String,
        binary: String,
        optPrefix: String,
        nvmPrefix: String
    ) -> [String] {
        var results: [String] = []
        let roots: [(path: String, prefix: String, suffix: String)] = [
            ("\(home)/opt", optPrefix, "bin"),
            ("\(home)/.nvm/versions/node", nvmPrefix, "bin"),
            ("\(home)/.fnm/node-versions", nvmPrefix, "installation/bin"),
        ]
        for root in roots where !root.prefix.isEmpty {
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { continue }
            let versions = entries
                .filter { $0.hasPrefix(root.prefix) }
                .sorted { versionTuple($0, prefix: root.prefix) > versionTuple($1, prefix: root.prefix) }
            for entry in versions {
                results.append("\(root.path)/\(entry)/\(root.suffix)/\(binary)")
            }
        }
        return results
    }

    nonisolated private static func versionTuple(_ entry: String, prefix: String) -> (Int, Int, Int) {
        let digits = entry.dropFirst(prefix.count).split(separator: ".").map { Int($0) ?? 0 }
        return (digits.count > 0 ? digits[0] : 0,
                digits.count > 1 ? digits[1] : 0,
                digits.count > 2 ? digits[2] : 0)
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
        var candidateFiles = versionedBinaryCandidates(
            home: home,
            binary: "node",
            optPrefix: "node-v",
            nvmPrefix: "v"
        )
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
        guard let reservation = bindPort(port) else { return false }
        close(reservation)
        return true
    }

    /// Binds `127.0.0.1:port` and returns the still-open descriptor. The caller
    /// holds this reservation across the launch boundary so a concurrent
    /// instance cannot pick the same port between the free check and the
    /// child's real bind. Must be closed immediately before spawning.
    private func releasePortReservation() {
        guard portReservation >= 0 else { return }
        close(portReservation)
        portReservation = -1
    }

    nonisolated static func bindPort(_ port: UInt16) -> Int32? {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else { return nil }
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(descriptor, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            close(descriptor)
            return nil
        }
        return descriptor
    }

    // MARK: - Orphan reaping

    /// The pid (== process group id) and port of the server this app launched
    /// last. Written on spawn so a crash / force-quit can be cleaned up next
    /// launch, and so a server deliberately kept running can be adopted
    /// instead of starting a second process against the same data directory.
    nonisolated private static var pidFileURL: URL {
        applicationSupportDirectory().appendingPathComponent("server.pid")
    }

    struct ServerPIDRecord: Equatable {
        let pid: pid_t
        let port: UInt16
    }

    nonisolated private static let pidFileLock = NSLock()

    nonisolated private static func withPIDFileLock<T>(_ body: () -> T) -> T {
        pidFileLock.lock()
        defer { pidFileLock.unlock() }
        return body()
    }

    /// Parses both the current `pid:port` format and the legacy pid-only one.
    nonisolated static func readPIDRecord() -> ServerPIDRecord? {
        withPIDFileLock {
            readPIDRecord(at: pidFileURL)
        }
    }

    nonisolated static func readPIDRecord(at url: URL) -> ServerPIDRecord? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":").map(String.init)
        guard let pid = parts.first.flatMap({ pid_t($0) }), pid > 1 else { return nil }
        let port = parts.count > 1 ? UInt16(parts[1]) : nil
        return ServerPIDRecord(pid: pid, port: port ?? UInt16(max(1024, min(AppSettings.basePort, 65_000))))
    }

    nonisolated static func writePIDFile(_ pid: pid_t?, port: UInt16? = nil) {
        withPIDFileLock {
            writePIDFileUnlocked(pid, port: port, at: pidFileURL)
        }
    }

    nonisolated static func writePIDFile(_ pid: pid_t?, port: UInt16? = nil, at url: URL) {
        withPIDFileLock {
            writePIDFileUnlocked(pid, port: port, at: url)
        }
    }

    nonisolated private static func writePIDFileUnlocked(
        _ pid: pid_t?,
        port: UInt16?,
        at url: URL
    ) {
        guard let pid else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let text = port.map { "\(pid):\($0)" } ?? String(pid)
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Drops the PID record only when it still names `pid`.
    ///
    /// `stop()` clears the record from a detached task after the process group
    /// exits, which can take up to 3s. If the user hits Start inside that
    /// window the new server has already written its own PID; an unconditional
    /// delete would erase the live record, so the next launch could not adopt
    /// or reap it and a second server would start on the same data directory.
    nonisolated static func clearPIDFile(ifMatching pid: pid_t) {
        clearPIDFile(ifMatching: pid, at: pidFileURL)
    }

    nonisolated static func clearPIDFile(ifMatching pid: pid_t, at url: URL) {
        withPIDFileLock {
            guard let record = readPIDRecord(at: url), record.pid == pid else { return }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Drops the PID record only when the process it names is gone.
    ///
    /// During an adoption probe `serverProcess` is still nil while the
    /// recorded server is alive. Deleting the record there would orphan that
    /// process and let the next launch start a second server against the same
    /// data directory.
    nonisolated static func clearStalePIDRecord() {
        clearStalePIDRecord(at: pidFileURL)
    }

    nonisolated static func clearStalePIDRecord(at url: URL) {
        withPIDFileLock {
            if let record = readPIDRecord(at: url), isProcessAlive(record.pid) { return }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Terminates a server group left over from a previous run that never got
    /// a clean `applicationWillTerminate`. Skipped when the user opted to keep
    /// the server running between launches.
    nonisolated static func reapOrphanedServer() {
        guard AppSettings.quitBehavior == .stopServer else { return }
        guard let record = withPIDFileLock({ readPIDRecord(at: pidFileURL) }) else { return }
        let pid = record.pid
        guard isProcessAlive(pid) else {
            clearPIDFile(ifMatching: pid)
            return
        }
        // Guard against pid reuse: only signal a process that is really the
        // deveco server, never an unrelated app that inherited the number.
        guard processLooksLikeDeveco(pid) else {
            // The PID now belongs to something else, so this record is stale.
            clearPIDFile(ifMatching: pid)
            return
        }
        // Older/adopted servers may not lead their own process group. Capture
        // the fact once, while the leader is alive, and fall back to signalling
        // the leader PID directly instead of silently missing it.
        let ownsGroup = getpgid(pid) == pid
        func treeAlive() -> Bool {
            if isProcessAlive(pid) { return true }
            guard ownsGroup else { return false }
            let result = kill(-pid, 0)
            return result == 0 || errno == EPERM
        }
        func signalTree(_ signal: Int32) {
            if ownsGroup {
                _ = kill(-pid, signal)
            } else {
                _ = kill(pid, signal)
            }
        }
        signalTree(SIGTERM)
        for _ in 0..<20 {
            usleep(50_000)
            if !treeAlive() {
                clearPIDFile(ifMatching: pid)
                return
            }
        }
        signalTree(SIGKILL)
        for _ in 0..<20 {
            usleep(50_000)
            if !treeAlive() {
                clearPIDFile(ifMatching: pid)
                return
            }
        }
        // Still alive: keep the PID record so a later launch can try again.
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

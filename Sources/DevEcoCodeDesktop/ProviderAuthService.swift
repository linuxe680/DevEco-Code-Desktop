import Foundation
import AppKit

enum ProviderAuthError: LocalizedError {
    case cliUnavailable
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .cliUnavailable:
            return NSLocalizedString(
                "deveco CLI was not found. Configure its path in Settings first.",
                comment: ""
            )
        case .commandFailed(let message):
            return message
        }
    }
}

enum ProviderAuthService {
    private static let listTimeout: TimeInterval = 15
    private static let loginTimeout: TimeInterval = 10 * 60
    private static let credentialCopyLock = NSLock()

    nonisolated static func login(provider: String) async throws {
        guard ServerManager.resolveDevecoExecutable() != nil else {
            throw ProviderAuthError.cliUnavailable
        }
        let dataDirectory = ServerManager.dataDirectory
        try? FileManager.default.createDirectory(
            at: dataDirectory,
            withIntermediateDirectories: true
        )
        let output = try await runAsync(
            arguments: ["providers", "login", "-p", provider],
            timeout: loginTimeout,
            environmentOverrides: ["XDG_DATA_HOME": dataDirectory.path],
            onAuthorizationURL: { url in
                _ = await MainActor.run {
                    NSWorkspace.shared.open(url)
                }
            }
        )
        guard output.status == 0 else {
            throw ProviderAuthError.commandFailed(commandMessage(output))
        }
    }

    nonisolated static func logout(provider: String) async throws {
        let files = credentialFileURLs().filter { credentialFileHasCredential($0) }
        guard !files.isEmpty else { return }
        for file in files {
            // `deveco providers logout` honours XDG_DATA_HOME, so sign out of
            // every store the app may have read credentials from.
            let dataHome = file
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            let output = try await runAsync(
                arguments: ["providers", "logout", provider],
                timeout: listTimeout,
                environmentOverrides: ["XDG_DATA_HOME": dataHome.path],
                timeoutMessage: "Timed out waiting for deveco sign-out."
            )
            if output.status != 0 {
                throw ProviderAuthError.commandFailed(commandMessage(output))
            }
        }
    }

    nonisolated static func hasDevecoCredential() -> Bool {
        if let override = ProcessInfo.processInfo.environment["XDG_DATA_HOME"], !override.isEmpty {
            let url = URL(fileURLWithPath: override)
                .appendingPathComponent("deveco", isDirectory: true)
                .appendingPathComponent("auth.json")
            return credentialFileHasCredential(url)
        }
        guard let server = serverCredentialFileURL(),
              let legacy = legacyCredentialFileURL() else { return false }
        // The server data directory is authoritative once it has credentials;
        // a stale legacy file must not override an explicit sign-out there.
        if credentialFileHasCredential(server) { return true }
        if FileManager.default.fileExists(atPath: server.path) { return false }
        return credentialFileHasCredential(legacy)
    }

    /// Older CLI sessions wrote to `~/.local/share/deveco`; the managed server
    /// reads `XDG_DATA_HOME`, so a pre-existing sign-in could look valid in the
    /// UI while `/api/model` stayed empty. Copy it once, never overwrite a
    /// newer credential already owned by the app data directory.
    nonisolated static func ensureCredentialAvailableToServer() {
        guard let defaultSource = legacyCredentialFileURL(),
              let xdgSource = xdgCredentialFileURL(),
              let target = serverCredentialFileURL() else { return }
        guard !credentialFileHasCredential(target) else { return }
        let source: URL
        if credentialFileHasCredential(defaultSource) {
            source = defaultSource
        } else if credentialFileHasCredential(xdgSource) {
            source = xdgSource
        } else {
            return
        }
        _ = copyCredentialIfNeeded(from: source, to: target)
    }

    /// Replaces an existing target only when it holds no credential. A
    /// truncated or half-written `auth.json` used to block `copyItem` (which
    /// fails when the destination exists), and the swallowed error left the
    /// user signed out with a valid legacy credential on disk. The copy goes
    /// through a sibling temp file so a failure cannot leave a partial target.
    nonisolated static func copyCredentialIfNeeded(from source: URL, to target: URL) -> Bool {
        credentialCopyLock.lock()
        defer { credentialCopyLock.unlock() }
        guard !credentialFileHasCredential(target) else { return true }
        guard credentialFileHasCredential(source) else { return false }
        let fm = FileManager.default
        let directory = target.deletingLastPathComponent()
        let temp = directory.appendingPathComponent(
            ".auth.json.tmp-\(UUID().uuidString)"
        )
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: temp)
            // `rename(2)` atomically replaces a regular file in the same
            // directory. Removing the target first left a window where a
            // failed move destroyed a previously valid credential.
            let renamed = temp.path.withCString { tempPath in
                target.path.withCString { targetPath in
                    rename(tempPath, targetPath)
                }
            }
            guard renamed == 0 else {
                let code = errno
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(code),
                    userInfo: [
                        NSLocalizedDescriptionKey: String(cString: strerror(code)),
                    ]
                )
            }
            return true
        } catch {
            try? fm.removeItem(at: temp)
            return false
        }
    }

    private nonisolated static func credentialFileHasCredential(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) else { return false }
        if let array = object as? [Any] {
            return !array.isEmpty
        }
        if let dictionary = object as? [String: Any] {
            return !dictionary.isEmpty
        }
        return false
    }

    private struct CommandOutput {
        let status: Int32
        let text: String
    }

    /// The final readability callback can race `terminationHandler`. Wait for
    /// the handler to observe EOF, then read any bytes that arrived after the
    /// process exited so a login error cannot lose its last line.
    static func drainFinalOutput(
        handle: FileHandle,
        reachedEOF: OutputBox.EOFFlag,
        append: (Data) -> Void = { _ in }
    ) async {
        let deadline = Date().addingTimeInterval(0.5)
        while !reachedEOF.isSet, Date() < deadline {
            let chunk = handle.availableData
            if !chunk.isEmpty { append(chunk) }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let chunk = handle.availableData
        if !chunk.isEmpty { append(chunk) }
    }

    private nonisolated static func runAsync(
        arguments: [String],
        timeout: TimeInterval,
        environmentOverrides: [String: String] = [:],
        onAuthorizationURL: (@Sendable (URL) async -> Void)? = nil,
        timeoutMessage: String = "Timed out waiting for deveco sign-in."
    ) async throws -> CommandOutput {
        guard let executable = ServerManager.resolveDevecoExecutable() else {
            throw ProviderAuthError.cliUnavailable
        }
        let task = Process()
        task.executableURL = executable
        task.arguments = arguments
        var environment = ServerManager.cliEnvironment(executable: executable)
        environment.merge(environmentOverrides) { _, new in new }
        task.environment = environment
        task.standardInput = FileHandle.nullDevice

        let output = Pipe()
        let outputHandle = output.fileHandleForReading
        let outputBox = OutputBox()
        let outputReachedEOF = OutputBox.EOFFlag()
        let outputCollector = OutputCollector(
            handle: outputHandle,
            outputBox: outputBox,
            reachedEOF: outputReachedEOF,
            onAuthorizationURL: onAuthorizationURL
        )
        outputCollector.start()
        task.standardOutput = output
        task.standardError = output

        do {
            try task.run()
        } catch {
            await outputCollector.stop()
            throw ProviderAuthError.commandFailed(error.localizedDescription)
        }

        let termination = AsyncProcessTermination(timeout: timeout)
        task.terminationHandler = { process in
            termination.finish(status: process.terminationStatus)
        }
        let status = await termination.wait()
        if status == nil {
            task.terminate()
            let graceDeadline = Date().addingTimeInterval(0.2)
            while task.isRunning, Date() < graceDeadline {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            if task.isRunning {
                kill(task.processIdentifier, SIGKILL)
            }
            task.waitUntilExit()
            await outputCollector.stop()
            throw ProviderAuthError.commandFailed(NSLocalizedString(timeoutMessage, comment: ""))
        }
        await outputCollector.stop()
        let text = outputBox.text
        return CommandOutput(status: status ?? -1, text: text)
    }

    final class OutputBox: @unchecked Sendable {
        private let lock = DispatchSemaphore(value: 1)
        private var data = Data()
        private var openedURL: URL?

        final class EOFFlag: @unchecked Sendable {
            private let lock = DispatchSemaphore(value: 1)
            private var value = false

            var isSet: Bool {
                lock.wait()
                defer { lock.signal() }
                return value
            }

            func set() {
                lock.wait()
                value = true
                lock.signal()
            }
        }

        private let reachedEOF = EOFFlag()

        func append(_ chunk: Data) -> URL? {
            lock.wait()
            defer { lock.signal() }
            data.append(chunk)
            let text = String(data: data, encoding: .utf8) ?? ""
            let discovered = ProviderAuthService.authorizationURL(from: text)
            guard discovered != openedURL else { return nil }
            openedURL = discovered
            return discovered
        }

        var text: String {
            lock.wait()
            defer { lock.signal() }
            return String(data: data, encoding: .utf8) ?? ""
        }
    }

    /// All pipe reads happen on one serial queue. The previous design let
    /// `readabilityHandler` and `drainFinalOutput` call `availableData` at
    /// the same time when a child kept the write end open past exit;
    /// `FileHandle` does not support concurrent readers.
    private final class OutputCollector: @unchecked Sendable {
        private let handle: FileHandle
        private let outputBox: OutputBox
        private let reachedEOF: OutputBox.EOFFlag
        private let onAuthorizationURL: (@Sendable (URL) async -> Void)?
        private let queue = DispatchQueue(label: "DevEcoCodeDesktop.auth-output")

        init(
            handle: FileHandle,
            outputBox: OutputBox,
            reachedEOF: OutputBox.EOFFlag,
            onAuthorizationURL: (@Sendable (URL) async -> Void)?
        ) {
            self.handle = handle
            self.outputBox = outputBox
            self.reachedEOF = reachedEOF
            self.onAuthorizationURL = onAuthorizationURL
        }

        func start() {
            handle.readabilityHandler = { [weak self] handle in
                guard let self else { return }
                self.queue.sync {
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        self.reachedEOF.set()
                        handle.readabilityHandler = nil
                        return
                    }
                    self.append(chunk)
                }
            }
        }

        func stop() async {
            await withCheckedContinuation { continuation in
                queue.async {
                    self.handle.readabilityHandler = nil
                    ProviderAuthService.drainFinalOutputSync(
                        handle: self.handle,
                        reachedEOF: self.reachedEOF,
                        append: { self.append($0) }
                    )
                    continuation.resume()
                }
            }
        }

        private func append(_ chunk: Data) {
            guard let discoveredURL = outputBox.append(chunk) else { return }
            guard let onAuthorizationURL else { return }
            Task.detached(priority: .utility) {
                await onAuthorizationURL(discoveredURL)
            }
        }
    }

    private static func drainFinalOutputSync(
        handle: FileHandle,
        reachedEOF: OutputBox.EOFFlag,
        append: (Data) -> Void
    ) {
        let deadline = Date().addingTimeInterval(0.5)
        while !reachedEOF.isSet, Date() < deadline {
            let chunk = handle.availableData
            if !chunk.isEmpty { append(chunk) }
            Thread.sleep(forTimeInterval: 0.02)
        }
        let chunk = handle.availableData
        if !chunk.isEmpty { append(chunk) }
    }

    private final class AsyncProcessTermination: @unchecked Sendable {
        private let lock = DispatchSemaphore(value: 1)
        private var continuation: CheckedContinuation<Int32?, Never>?
        private var status: Int32?

        init(timeout: TimeInterval) {
            Task.detached(priority: .utility) { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self?.finish(status: nil)
            }
        }

        func finish(status: Int32?) {
            lock.wait()
            guard self.status == nil else {
                lock.signal()
                return
            }
            self.status = status
            let continuation = self.continuation
            self.continuation = nil
            lock.signal()
            continuation?.resume(returning: status)
        }

        func wait() async -> Int32? {
            await withCheckedContinuation { continuation in
                lock.wait()
                if let status {
                    lock.signal()
                    continuation.resume(returning: status)
                } else {
                    self.continuation = continuation
                    lock.signal()
                }
            }
        }
    }

    /// Only the official DevEco Studio login hosts may be opened automatically.
    /// A substring check let lookalikes such as `devecostudio.attacker.com`
    /// through.
    nonisolated static func isTrustedAuthorizationHost(_ host: String) -> Bool {
        let normalized = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return normalized == "devecostudio.huawei.com"
            || normalized.hasSuffix(".devecostudio.huawei.com")
    }

    private nonisolated static func authorizationURL(from output: String) -> URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        return detector.matches(
            in: output,
            options: [],
            range: NSRange(output.startIndex..., in: output)
        )
        .compactMap { match -> URL? in
            guard let url = match.url,
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http",
                  let host = url.host,
                  isTrustedAuthorizationHost(host) else { return nil }
            return url
        }
        .first
    }

    /// Test hook exposing the link filter without spawning the CLI.
    nonisolated static func authorizationURLForTesting(from output: String) -> URL? {
        authorizationURL(from: output)
    }

    private nonisolated static func commandMessage(_ output: CommandOutput) -> String {
        let lines = output.text
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .map(ServerManager.redact)
        let detail = lines
            .last(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            ?? NSLocalizedString("The deveco command failed.", comment: "")
        return "\(detail) (exit \(output.status))"
    }

    private nonisolated static func credentialFileURLs() -> [URL] {
        var urls: [URL] = []
        if let override = ProcessInfo.processInfo.environment["XDG_DATA_HOME"], !override.isEmpty {
            urls.append(
                URL(fileURLWithPath: override)
                    .appendingPathComponent("deveco", isDirectory: true)
                    .appendingPathComponent("auth.json")
            )
        }
        if let server = serverCredentialFileURL() { urls.append(server) }
        if let legacy = legacyCredentialFileURL() { urls.append(legacy) }
        if let xdg = xdgCredentialFileURL() { urls.append(xdg) }
        var seen = Set<URL>()
        return urls.filter { seen.insert($0).inserted }
    }

    private nonisolated static func serverCredentialFileURL() -> URL? {
        ServerManager.dataDirectory
            .appendingPathComponent("deveco", isDirectory: true)
            .appendingPathComponent("auth.json")
    }

    private nonisolated static func legacyCredentialFileURL() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return URL(fileURLWithPath: home)
            .appendingPathComponent(".local/share/deveco/auth.json")
    }

    private nonisolated static func xdgCredentialFileURL() -> URL? {
        guard let xdg = ProcessInfo.processInfo.environment["XDG_DATA_HOME"], !xdg.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: xdg)
            .appendingPathComponent("deveco", isDirectory: true)
            .appendingPathComponent("auth.json")
    }
}

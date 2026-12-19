import Foundation
import os

/// Consumes the server's `GET /event` SSE stream.
///
/// Frames are buffered as `Data` and only converted to `String` once complete:
/// converting each network chunk separately would corrupt multi-byte UTF-8
/// characters (e.g. CJK text) split across chunk boundaries.
final class EventStream: NSObject, URLSessionDataDelegate {
    var onEvent: ((DevEvent) -> Void)?
    var onDisconnect: (() -> Void)?
    /// Fired when the socket has been silent long enough to look dead.
    var onStalled: (() -> Void)?
    /// Fired when the server answers the SSE request with a fatal HTTP
    /// response. The caller must stop reconnecting and show a diagnosis —
    /// silently retrying a 401/404 forever leaves the UI stuck with no cause.
    var onFatalResponse: ((Int?, String) -> Void)?

    private var session: URLSession?
    private var task: URLSessionDataTask?
    /// Distinguishes a real connection that was later shut down from the
    /// pre-connect state used by direct delegate tests. Once a stream has
    /// connected, callbacks from any task other than the current one are stale.
    private var hasConnected = false
    private var buffer = Data()
    /// Bytes already scanned with no terminator found. Keeps long, fragmented
    /// frames from being rescanned from byte zero on every network chunk.
    private var scanOffset = 0
    /// JSON/SSE text parsing runs here instead of the main queue: a long tool
    /// output frame can otherwise block a streaming frame. Frames are decoded
    /// serially, then delivered to `onEvent` on the main queue in order.
    private let decodeQueue = DispatchQueue(
        label: "DevEcoCodeDesktop.event-decode",
        qos: .userInitiated
    )
    /// Guards the generation counter read from both the main queue and
    /// `decodeQueue`. A reconnect/close bumps it so already-queued frames
    /// cannot reach the new connection.
    private let generationLock = NSLock()
    private var generationStorage: UInt64 = 0
    /// Shared snapshot of the callback target. The background decoder must
    /// not form a weak reference to `self` while the owning store releases it:
    /// ARC can already be tearing down the Objective-C object, and objc weak
    /// registration then aborts the process. Keeping the snapshot in a box
    /// lets queued frames check the generation without touching `self`.
    private let callbacks = Callbacks()
    /// Existing tests drive `ingest` synchronously and assert immediately.
    /// Production leaves this false; the async path is covered separately.
    var decodeSynchronouslyForTesting = false
    private var lastReceiveDate: Date?
    /// When the current socket opened. A server that accepts the connection
    /// but never sends a single byte must still trip the stall guard.
    private var connectedAt: Date?
    private var stalledCheck: DispatchSourceTimer?
    /// Set when the server answers the SSE request with something other than a
    /// 200 event-stream (401/404, an HTML error page, a proxy interstitial).
    private(set) var lastHTTPStatus: Int?

    private static let failureWarningThreshold = 5

    private final class Callbacks: @unchecked Sendable {
        private let lock = NSLock()
        private var onEvent: ((DevEvent) -> Void)?
        private var generation: UInt64 = 0
        private var consecutiveDecodeFailures = 0

        func update(onEvent: ((DevEvent) -> Void)?, generation: UInt64) {
            lock.lock()
            self.onEvent = onEvent
            self.generation = generation
            lock.unlock()
        }

        func deliver(_ event: DevEvent, expectedGeneration: UInt64) {
            lock.lock()
            let valid = generation == expectedGeneration
            let handler = valid ? onEvent : nil
            lock.unlock()
            handler?(event)
        }

        func noteDecoded() {
            lock.lock()
            consecutiveDecodeFailures = 0
            lock.unlock()
        }

        /// Returns true only on the frame that crosses the warning threshold,
        /// so a schema regression is logged once per burst instead of per frame.
        func noteDecodeFailure() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            consecutiveDecodeFailures += 1
            return consecutiveDecodeFailures == Self.failureWarningThreshold
        }

        func resetDecodeFailures() {
            lock.lock()
            consecutiveDecodeFailures = 0
            lock.unlock()
        }

        var consecutiveDecodeFailuresForTesting: Int {
            lock.lock()
            defer { lock.unlock() }
            return consecutiveDecodeFailures
        }

        private static let failureWarningThreshold = 5
    }

    /// True once any SSE byte (including `: keepalive` comments) has arrived.
    /// The UI uses this to distinguish "connected but thinking" from a dead
    /// socket instead of appearing frozen with no explanation.
    private(set) var isReceivingHeartbeats = false

    /// Whether a live SSE task exists. Used by SessionStore.connect to avoid
    /// tearing down and rebuilding the stream when SwiftUI re-emits the same
    /// baseURL after an unrelated ServerManager state change.
    var isConnected: Bool { task != nil }
    var currentTaskForTesting: URLSessionDataTask? { task }

    fileprivate static func makeStalledCheckTimer() -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        return timer
    }

    override init() {
        super.init()
    }

    private func ensureStalledCheck() {
        guard stalledCheck == nil else { return }
        let timer = Self.makeStalledCheckTimer()
        timer.setEventHandler { [weak self] in
            guard let self,
                  self.task != nil,
                  self.heartbeatIsStale() else { return }
            Log.stream.warning("SSE heartbeat stalled — forcing reconnect")
            self.onStalled?()
        }
        timer.resume()
        stalledCheck = timer
    }

    deinit {
        shutdown()
    }

    private var streamGeneration: UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generationStorage
    }

    private func bumpStreamGeneration() {
        generationLock.lock()
        generationStorage &+= 1
        generationLock.unlock()
    }

    private func resetDecodeFailures() {
        callbacks.resetDecodeFailures()
    }

    func connect(baseURL: URL) {
        disconnect()
        hasConnected = true
        callbacks.update(onEvent: onEvent, generation: streamGeneration)
        ensureStalledCheck()
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringCacheData
        configuration.timeoutIntervalForRequest = .infinity
        configuration.timeoutIntervalForResource = .infinity
        configuration.waitsForConnectivity = true
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
        let request = URLRequest(url: baseURL.appendingPathComponent("event"))
        task = session?.dataTask(with: request)
        task?.resume()
        connectedAt = Date()
        Log.stream.info("SSE connecting to \(baseURL.absoluteString, privacy: .public)")
    }

    func disconnect() {
        shutdown()
    }

    /// Explicit terminal lifecycle: cancels the socket, watchdog and pending
    /// decoded-frame delivery. `disconnect()` calls this too, but callers that
    /// own a stream should be able to state that it is going away without
    /// depending on `deinit` (which may run on an arbitrary thread).
    func shutdown() {
        bumpStreamGeneration()
        callbacks.update(onEvent: nil, generation: streamGeneration)
        // Nil out the task first so the completion callback knows the close
        // was intentional and does not trigger a reconnect.
        task?.cancel()
        task = nil
        session?.invalidateAndCancel()
        session = nil
        buffer = Data()
        scanOffset = 0
        lastReceiveDate = nil
        connectedAt = nil
        isReceivingHeartbeats = false
        lastHTTPStatus = nil
        resetDecodeFailures()
        stalledCheck?.cancel()
        stalledCheck = nil
    }

    /// Explicit helpers for the two response dispositions. Keeping the raw
    /// URLSession callback thin avoids repeating session teardown and gives
    /// tests direct coverage of the fatal-path state transitions.
    func acceptResponse(statusCode: Int, contentType: String) {
        lastHTTPStatus = statusCode
    }

    func rejectResponse(statusCode: Int?, contentType: String) {
        bumpStreamGeneration()
        lastHTTPStatus = statusCode
        // Mirror a cancelled task: no socket is live after a fatal response,
        // so a later didCompleteWithError must not trigger a reconnect.
        task = nil
        // No socket remains to watch, so stop the 5s heartbeat timer as well;
        // leaving it armed only produces idle wakeups until the next connect.
        stalledCheck?.cancel()
        stalledCheck = nil
        session?.invalidateAndCancel()
        session = nil
        resetDecodeFailures()
        onFatalResponse?(statusCode, contentType)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if hasConnected, self.task !== dataTask { return }
        lastReceiveDate = Date()
        isReceivingHeartbeats = true
        ingest(data)
    }

    /// Reject non-SSE responses up front. Previously a 401/404 (or an HTML
    /// error page) was consumed as an empty stream and reconnected forever,
    /// leaving the UI stuck on "reconnecting" with no diagnosis.
    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if hasConnected, self.task !== dataTask {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.allow)
            return
        }
        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        // Missing Content-Type is tolerated for older builds; an explicit
        // non-event-stream type (usually text/html) is a hard failure.
        if Self.isRejectableResponse(statusCode: http.statusCode, contentType: contentType) {
            Log.stream.warning(
                "SSE rejected: HTTP \(http.statusCode, privacy: .public) \(contentType, privacy: .public)"
            )
            completionHandler(.cancel)
            rejectResponse(statusCode: http.statusCode, contentType: contentType)
            return
        }
        acceptResponse(statusCode: http.statusCode, contentType: contentType)
        completionHandler(.allow)
    }

    /// Pure predicate so the rejection policy is testable without a socket.
    static func isRejectableResponse(statusCode: Int, contentType: String) -> Bool {
        let type = contentType.lowercased()
        let isEventStream = type.isEmpty || type.contains("text/event-stream")
        return statusCode != 200 || !isEventStream
    }

    /// Test seam: whether the 5s heartbeat watchdog is armed.
    var isStalledCheckActive: Bool { stalledCheck != nil }

    /// A socket with no bytes for longer than `timeout` is likely dead. DevEco
    /// normally sends periodic SSE comments, so 15s is a conservative guard.
    /// The timer fires every 5s, so the timeout must be >= 2 timer intervals
    /// to avoid false positives on a slightly slow but healthy connection.
    func heartbeatIsStale(timeout: TimeInterval = 15) -> Bool {
        guard let reference = lastReceiveDate ?? connectedAt else { return false }
        let elapsed = Date().timeIntervalSince(reference)
        return elapsed >= max(0, timeout)
    }

    var callbacksConsecutiveDecodeFailuresForTesting: Int {
        callbacks.consecutiveDecodeFailuresForTesting
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard self.task === task else { return }
        self.task = nil
        Log.stream.info("SSE closed (error: \(error?.localizedDescription ?? "clean close", privacy: .public))")
        // A rejected HTTP response nils `task` before cancelling, so it never
        // reaches this point and cannot drag the caller into a reconnect loop.
        // Reconnect on any close we did not initiate, including a clean close
        // (error == nil) after the server restarts.
        onDisconnect?()
    }

    /// Appends raw bytes and drains every complete SSE frame from the buffer.
    /// Exposed for tests.
    func ingest(_ data: Data) {
        lastReceiveDate = Date()
        isReceivingHeartbeats = true
        callbacks.update(onEvent: onEvent, generation: streamGeneration)
        buffer.append(data)
        let generation = streamGeneration
        let synchronous = decodeSynchronouslyForTesting
        while let frame = nextFrameData() {
            if synchronous {
                handleFrame(frame, generation: generation)
            } else {
                let callbacks = self.callbacks
                let frameIsKeepalive = {
                    guard let text = String(data: frame, encoding: .utf8) else { return false }
                    return !text.split(separator: "\n").contains { line in
                        line.trimmingCharacters(in: .whitespaces).hasPrefix("data:")
                    }
                }
                decodeQueue.async {
                    EventStream.decodeDetachedFrame(
                        frame,
                        generation: generation,
                        callbacks: callbacks,
                        onDecodeFailure: { callbacks.noteDecodeFailure() },
                        isKeepalive: frameIsKeepalive
                    )
                }
            }
        }
    }

    private func nextFrameData() -> Data? {
        // 逐字节扫描空行（LF LF 或 CR LF CR LF），避免 UTF-8 多字节字符
        // 跨网络分片时被切断——我们只在完整帧边界处转为 String。
        // Scan raw bytes in place: `[UInt8](buffer)` copied the whole buffer
        // for every chunk, which becomes expensive for long tool output.
        var found: (frameEnd: Int, consumeEnd: Int)?
        buffer.withUnsafeMutableBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            let count = rawBuffer.count
            var i = scanOffset
            while i < count, found == nil {
                if bytes[i] == 0x0A { // LF
                    let hasCR = i > 0 && bytes[i - 1] == 0x0D
                    let terminatorStart = hasCR ? i - 1 : i
                    if i + 1 < count, bytes[i + 1] == 0x0A {
                        // "\n\n" 或 "\r\n\n"
                        found = (terminatorStart, i + 2)
                    } else if hasCR, i + 2 < count, bytes[i + 1] == 0x0D, bytes[i + 2] == 0x0A {
                        // "\r\n\r\n"
                        found = (i - 1, i + 3)
                    }
                } else if bytes[i] == 0x0D, // 兼容 "\n\r\n"
                          i > 0, bytes[i - 1] == 0x0A,
                          i + 1 < count, bytes[i + 1] == 0x0A {
                    found = (i - 1, i + 2)
                }
                i += 1
            }
            // No complete frame: retain one byte of overlap so a CR/LF pair
            // split across two network chunks can still be recognised.
            if found == nil { scanOffset = max(0, count - 1) }
        }
        guard let found else { return nil }
        let frame = buffer.subdata(in: buffer.startIndex..<(buffer.startIndex + found.frameEnd))
        buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + found.consumeEnd))
        scanOffset = 0
        return frame
    }

    private func handleFrame(_ data: Data, generation: UInt64) {
        guard generation == streamGeneration else { return }
        guard let frame = String(data: data, encoding: .utf8) else { return }
        var payloads: [String] = []
        var eventName: String?
        // Swift treats "\r\n" as a *single* Character, so `split(separator:
        // "\n")` cannot split a CRLF frame — the whole frame collapsed into
        // one line, and the `event:` name swallowed the following `data:`
        // line, which then failed to decode. Normalize every SSE line ending
        // (CRLF, lone CR, LF) to "\n" before splitting.
        let normalized = frame
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("data:") {
                payloads.append(String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces))
            } else if line.hasPrefix("event:"), eventName == nil {
                let name = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                if !name.isEmpty { eventName = name }
            }
        }
        guard !payloads.isEmpty else { return }
        // SSE allows one event to span several `data:` lines; join them.
        var payload = payloads.joined(separator: "\n")
        // Servers sometimes announce the type only in the SSE `event:` field
        // and send a bare JSON object in `data:`. Preserve that type instead of
        // counting a valid frame as a schema regression.
        if let eventName, let jsonData = payload.data(using: .utf8),
           var object = (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any],
           object["type"] == nil {
            object["type"] = eventName
            if let merged = try? JSONSerialization.data(withJSONObject: object) {
                payload = String(decoding: merged, as: UTF8.self)
            }
        }
        guard let json = payload.data(using: .utf8),
              let event = try? JSONDecoder.deveco.decode(DevEvent.self, from: json) else {
            let summary = ServerManager.redact(String(payload.prefix(120)))
            if callbacks.noteDecodeFailure() {
                Log.stream.warning("Dropped \(Self.failureWarningThreshold) consecutive SSE frames; server event schema may have changed. Payload prefix: \(summary, privacy: .public)")
            } else {
                Log.stream.debug("dropped undecodable SSE frame (\(summary, privacy: .public))")
            }
            return
        }
        callbacks.noteDecoded()
        Performance.signposter.emitEvent("SSE.frame.decoded", "type=\(event.type)")
        onEvent?(event)
    }

    private static func decodeDetachedFrame(
        _ data: Data,
        generation: UInt64,
        callbacks: Callbacks,
        onDecodeFailure: @escaping () -> Bool,
        isKeepalive: @escaping () -> Bool
    ) {
        let event = parseFrame(data)
        guard let event else {
            if isKeepalive() { return }
            let summary = ServerManager.redact(
                String(decoding: data.prefix(120), as: UTF8.self)
            )
            if onDecodeFailure() {
                Log.stream.warning("Dropped \(Self.failureWarningThreshold) consecutive SSE frames; server event schema may have changed. Payload prefix: \(summary, privacy: .public)")
            } else {
                Log.stream.debug("dropped undecodable SSE frame (\(summary, privacy: .public))")
            }
            return
        }
        callbacks.noteDecoded()
        Performance.signposter.emitEvent("SSE.frame.decoded", "type=\(event.type)")
        DispatchQueue.main.async {
            callbacks.deliver(event, expectedGeneration: generation)
        }
    }

    private static func parseFrame(_ data: Data) -> DevEvent? {
        guard let frame = String(data: data, encoding: .utf8) else { return nil }
        var payloads: [String] = []
        var eventName: String?
        let normalized = frame
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("data:") {
                payloads.append(String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces))
            } else if line.hasPrefix("event:"), eventName == nil {
                let name = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                if !name.isEmpty { eventName = name }
            }
        }
        guard !payloads.isEmpty else { return nil }
        var payload = payloads.joined(separator: "\n")
        if let eventName, let jsonData = payload.data(using: .utf8),
           var object = (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any],
           object["type"] == nil {
            object["type"] = eventName
            if let merged = try? JSONSerialization.data(withJSONObject: object) {
                payload = String(decoding: merged, as: UTF8.self)
            }
        }
        guard let json = payload.data(using: .utf8) else { return nil }
        return try? JSONDecoder.deveco.decode(DevEvent.self, from: json)
    }
}

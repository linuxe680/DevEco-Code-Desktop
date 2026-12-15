import XCTest
@testable import DevEcoCodeDesktop

final class EventStreamTests: XCTestCase {
    private var stream: EventStream!
    private var events: [DevEvent]!

    override func setUp() {
        super.setUp()
        stream = EventStream()
        stream.decodeSynchronouslyForTesting = true
        events = []
        stream.onEvent = { [weak self] event in self?.events.append(event) }
    }

    override func tearDown() {
        stream.shutdown()
        stream = nil
        super.tearDown()
    }

    func testFrameSplitInsideMultiByteCharacter() {
        let payload = #"{"type":"message.part.delta","properties":{"sessionID":"s1","messageID":"m1","partID":"p1","delta":"你好世界"}}"#
        let frame = Data("data: \(payload)\n\n".utf8)

        // Split inside the multi-byte character 界 (last 6 bytes are 界" }}).
        let cut = frame.count - 4
        stream.ingest(frame.subdata(in: 0..<cut))
        XCTAssertTrue(events.isEmpty, "should not emit before the frame terminator arrives")
        stream.ingest(frame.subdata(in: cut..<frame.count))

        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].type, "message.part.delta")
        XCTAssertEqual(events[0].property("delta"), "你好世界")
    }

    func testMultipleFramesInOneChunk() {
        let chunk = Data((
            #"data: {"type":"a","id":"1"}"# + "\n\n" +
            #"data: {"type":"b","id":"2"}"# + "\n\n"
        ).utf8)
        stream.ingest(chunk)
        XCTAssertEqual(events.map(\.type), ["a", "b"])
    }

    func testMultipleDataLinesAreJoined() {
        let chunk = Data((
            #"data: {"type":"b","properties":"# + "\n" +
            #"data: {"id":"3"}}"# + "\n\n"
        ).utf8)
        stream.ingest(chunk)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].type, "b")
        XCTAssertEqual(events[0].property("id"), "3")
    }

    func testCRLFTerminator() {
        let chunk = Data((#"data: {"type":"crlf","properties":{"id":"4"}}"# + "\r\n\r\n").utf8)
        stream.ingest(chunk)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].type, "crlf")
        XCTAssertEqual(events[0].property("id"), "4")
    }

    func testNonDataLinesAreIgnored() {
        let chunk = Data("event: message\ndata: {\"type\":\"e\"}\n: keepalive comment\n\n".utf8)
        stream.ingest(chunk)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].type, "e")
    }

    /// Some servers put the event type only in the SSE `event:` field and
    /// send a bare JSON object in `data:`. It must decode as a normal event.
    func testEventNameSuppliesMissingType() {
        let chunk = Data("event: message.part.updated\ndata: {\"properties\":{\"id\":\"p1\"}}\n\n".utf8)
        stream.ingest(chunk)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].type, "message.part.updated")
        XCTAssertEqual(events[0].property("id"), "p1")
    }

    /// A CRLF server leaves a "\r" at the end of the `event:` line.
    /// `trimmingCharacters(in: .whitespaces)` does not strip CR, so the
    /// injected type became "message.part.updated\r" and never matched the
    /// real event type — every frame of such a server was silently dropped.
    func testEventNameWithCRLFDoesNotKeepCarriageReturn() {
        let chunk = Data(
            "event: message.part.updated\r\ndata: {\"properties\":{\"id\":\"p2\"}}\r\n\r\n".utf8
        )
        stream.ingest(chunk)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].type, "message.part.updated")
        XCTAssertEqual(events[0].property("id"), "p2")
    }

    /// The same CRLF framing applied to a payload split over several `data:`
    /// lines: those lines must still be joined into one JSON object.
    func testMultipleDataLinesWithCRLFAreJoined() {
        let chunk = Data((
            #"data: {"type":"b","properties":"# + "\r\n" +
            #"data: {"id":"3"}}"# + "\r\n\r\n"
        ).utf8)
        stream.ingest(chunk)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].type, "b")
        XCTAssertEqual(events[0].property("id"), "3")
    }

    func testNonEventStreamResponseIsRejected() {
        let url = URL(string: "http://127.0.0.1:4096/event")!
        let task = URLSession.shared.dataTask(with: url)
        let response = HTTPURLResponse(
            url: url,
            statusCode: 401,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!

        var disposition: URLSession.ResponseDisposition?
        stream.urlSession(URLSession.shared, dataTask: task, didReceive: response) {
            disposition = $0
        }

        XCTAssertEqual(stream.lastHTTPStatus, 401)
        XCTAssertEqual(disposition, .cancel, "a 401 must not be consumed as an empty SSE stream")
    }

    func testEventStreamResponseIsAccepted() {
        let url = URL(string: "http://127.0.0.1:4096/event")!
        let task = URLSession.shared.dataTask(with: url)
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream; charset=utf-8"]
        )!

        var disposition: URLSession.ResponseDisposition?
        stream.urlSession(URLSession.shared, dataTask: task, didReceive: response) {
            disposition = $0
        }

        XCTAssertEqual(stream.lastHTTPStatus, 200)
        XCTAssertEqual(disposition, .allow)
    }

    func testPartialFrameIsBuffered() {
        stream.ingest(Data("data: {\"type\":\"par".utf8))
        XCTAssertTrue(events.isEmpty)
        stream.ingest(Data("tial\"}\n\n".utf8))
        XCTAssertEqual(events.map(\.type), ["partial"])
    }

    func testHeartbeatStallTracking() {
        XCTAssertFalse(stream.isReceivingHeartbeats)
        XCTAssertFalse(stream.heartbeatIsStale(timeout: 60))

        stream.ingest(Data(": keepalive\n\n".utf8))
        XCTAssertTrue(stream.isReceivingHeartbeats)
        XCTAssertFalse(stream.heartbeatIsStale(timeout: 60))
        XCTAssertFalse(stream.heartbeatIsStale(timeout: 60))
        XCTAssertTrue(stream.heartbeatIsStale(timeout: 0))

        stream.disconnect()
        XCTAssertFalse(stream.isReceivingHeartbeats)
    }

    func testConnectedSocketWithoutAnyBytesEventuallyLooksStale() {
        stream.connect(baseURL: URL(string: "http://127.0.0.1:1")!)
        defer { stream.disconnect() }
        XCTAssertFalse(stream.isReceivingHeartbeats)
        XCTAssertTrue(
            stream.heartbeatIsStale(timeout: 0),
            "a socket that never delivers a byte must not look healthy forever"
        )
    }

    func testLongFrameIsNotCorruptedByChunkedBytes() {
        let payload = #"{"type":"long","properties":{"text":""# + String(repeating: "中文代码 abc ", count: 400) + #""}}"#
        let frame = Data("data: \(payload)\n\n".utf8)
        var offset = 0
        while offset < frame.count {
            let end = min(offset + 7, frame.count)
            stream.ingest(frame.subdata(in: offset..<end))
            offset = end
        }
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].type, "long")
        XCTAssertEqual(events[0].property("text")?.count, 400 * "中文代码 abc ".count)
    }

    /// Production decodes off the main queue. Multiple frames arriving in one
    /// network chunk must still be delivered in order, and only on main.
    func testAsyncDecodeDeliversEventsInOrderOnMainQueue() {
        stream.decodeSynchronouslyForTesting = false
        let delivered = expectation(description: "three events delivered")
        delivered.expectedFulfillmentCount = 3
        stream.onEvent = { [weak self] event in
            XCTAssertTrue(Thread.isMainThread)
            self?.events.append(event)
            delivered.fulfill()
        }
        let chunkText = #"data: {"type":"a"}"# + "\n\n"
            + #"data: {"type":"b"}"# + "\n\n"
            + #"data: {"type":"c"}"# + "\n\n"
        let chunk = Data(chunkText.utf8)

        stream.ingest(chunk)
        XCTAssertTrue(events.isEmpty, "decoding must not block the ingest caller")

        wait(for: [delivered], timeout: 2)
        XCTAssertEqual(events.map(\.type), ["a", "b", "c"])
    }

    /// A disconnect bumps the generation before already-queued frames reach
    /// the main queue, so stale events from the old socket must be dropped.
    func testAsyncDecodeDropsQueuedFramesAfterDisconnect() {
        stream.decodeSynchronouslyForTesting = false
        let delivered = expectation(description: "stale frame must not be delivered")
        delivered.isInverted = true
        stream.onEvent = { _ in delivered.fulfill() }

        stream.ingest(Data(#"data: {"type":"stale"}"#.utf8) + Data("\n\n".utf8))
        stream.disconnect()

        wait(for: [delivered], timeout: 0.5)
        XCTAssertTrue(events.isEmpty)
    }

    func testExplicitShutdownDropsQueuedFramesAndStopsWatchdog() {
        stream.decodeSynchronouslyForTesting = false
        stream.connect(baseURL: URL(string: "http://127.0.0.1:1")!)
        XCTAssertTrue(stream.isStalledCheckActive)

        let delivered = expectation(description: "stale frame must not be delivered")
        delivered.isInverted = true
        stream.onEvent = { _ in delivered.fulfill() }
        stream.ingest(Data(#"data: {"type":"stale"}"#.utf8) + Data("\n\n".utf8))
        stream.shutdown()

        XCTAssertFalse(stream.isConnected)
        XCTAssertFalse(stream.isStalledCheckActive)
        wait(for: [delivered], timeout: 0.5)
        XCTAssertTrue(events.isEmpty)
    }

    func testAsyncDecodeTracksFailuresAfterValidFrame() {
        stream.decodeSynchronouslyForTesting = false
        let keepaliveIgnored = expectation(description: "heartbeat must not count as decode failure")
        keepaliveIgnored.isInverted = true
        let invalidIgnored = expectation(description: "invalid frame must not emit")
        invalidIgnored.isInverted = true
        let delivered = expectation(description: "two valid frames delivered")
        delivered.expectedFulfillmentCount = 2
        stream.onEvent = { [weak self] event in
            self?.events.append(event)
            if event.type != "a" {
                invalidIgnored.fulfill()
            }
            delivered.fulfill()
        }

        stream.ingest(Data("data: {\"type\":\"a\"}\n\n".utf8))
        stream.ingest(Data(": keepalive\n\n".utf8))
        stream.ingest(Data("data: not-json\n\n".utf8))
        stream.ingest(Data("data: {\"type\":\"a\"}\n\n".utf8))
        wait(for: [delivered, invalidIgnored], timeout: 2)

        XCTAssertEqual(events.map(\.type), ["a", "a"])
        XCTAssertEqual(stream.callbacksConsecutiveDecodeFailuresForTesting, 0)
        wait(for: [keepaliveIgnored], timeout: 0.2)
        stream.shutdown()
    }
}

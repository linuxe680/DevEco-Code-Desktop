import XCTest
@testable import DevEcoCodeDesktop

/// Covers the tenth audit round's render hot path: tool-output slicing off
/// by one, the per-message fingerprint cache (including the previously
/// unfingerprinted tool `input` / attachment metadata), and the
/// `StreamingReveal` append fast path.
final class ToolRenderFixTests: XCTestCase {

    // MARK: - ToolOutputView.slice

    /// An output whose line count exactly equals the limit and that ends
    /// with `\n` (terminal/Read output almost always does) must show fully
    /// with no phantom "… 1 more lines".
    func testSliceExactLimitWithTrailingNewlineShowsEverything() {
        var text = ""
        for index in 0..<ToolOutputView.collapsedLineLimit { text += "line \(index)\n" }
        let slice = ToolOutputView.slice(text, limit: ToolOutputView.collapsedLineLimit)
        XCTAssertEqual(slice.text, text, "byte-identical prefix expected")
        XCTAssertEqual(slice.hiddenLines, 0)
    }

    /// A longer `\n`-terminated output reports the true hidden count.
    func testSliceHiddenLinesForNewlineTerminatedOutput() {
        var text = ""
        for index in 0..<450 { text += "line \(index)\n" }
        let slice = ToolOutputView.slice(text, limit: 400)
        XCTAssertEqual(slice.hiddenLines, 50)
        XCTAssertTrue(slice.text.hasSuffix("\n"), "trailing newline is part of the shown content")
    }

    // MARK: - Fingerprint coverage

    private func messageWith(state: ToolState) -> MessageRecord {
        MessageRecord(
            info: MessageInfo(id: "m1", role: "assistant", modelID: nil, providerID: nil,
                              cost: nil, tokens: nil, time: nil),
            parts: [Part(id: "p1", type: "tool", text: nil, tool: "bash",
                         state: state, mime: nil, filename: nil, url: nil,
                         synthetic: nil, ignored: nil)]
        )
    }

    private func json(_ string: String) -> JSONValue {
        try! JSONDecoder().decode(JSONValue.self, from: Data(string.utf8))
    }

    /// Two tool parts differing only in `state.input` must produce different
    /// fingerprints (the tool card renders `state.input` directly; the old
    /// fingerprint ignored it and could render stale inputs).
    func testFingerprintDistinguishesToolInput() {
        let a = messageWith(state: ToolState(status: "running", title: nil, output: nil,
                                             error: nil, input: json(#"{"command":"ls"}"#), time: nil))
        let b = messageWith(state: ToolState(status: "running", title: nil, output: nil,
                                             error: nil, input: json(#"{"command":"pwd"}"#), time: nil))
        XCTAssertNotEqual(TranscriptRowCache.messageFingerprint(of: a),
                          TranscriptRowCache.messageFingerprint(of: b))
        // The cheap marker can only see a size hint for objects: same
        // top-level count → same marker (accepted boundary), different count
        // → different marker.
        XCTAssertEqual(TranscriptRowCache.marker(of: a), TranscriptRowCache.marker(of: b))
        let c = messageWith(state: ToolState(status: "running", title: nil, output: nil,
                                             error: nil, input: json(#"{"command":"ls","flag":true}"#), time: nil))
        XCTAssertNotEqual(TranscriptRowCache.marker(of: a), TranscriptRowCache.marker(of: c))
    }

    /// Attachment metadata participates in the marker — length-visible
    /// changes are detected immediately (a same-length mime rewrite is the
    /// documented marker boundary).
    func testMarkerDistinguishesAttachmentFields() {
        func message(mime: String?, url: String?) -> MessageRecord {
            MessageRecord(
                info: MessageInfo(id: "m2", role: "user", modelID: nil, providerID: nil,
                                  cost: nil, tokens: nil, time: nil),
                parts: [Part(id: "p1", type: "file", text: nil, tool: nil,
                             state: nil, mime: mime, filename: "shot.png", url: url,
                             synthetic: nil, ignored: nil)]
            )
        }
        let a = message(mime: "image/png", url: "data:image/png;base64,AAAA")
        let b = message(mime: "image/jpeg", url: "data:image/png;base64,AAAA")
        let c = message(mime: "image/png", url: "data:image/png;base64,AAAAAAAA")
        let d = message(mime: nil, url: "data:image/png;base64,AAAA")
        XCTAssertNotEqual(TranscriptRowCache.marker(of: a), TranscriptRowCache.marker(of: b))
        XCTAssertNotEqual(TranscriptRowCache.marker(of: a), TranscriptRowCache.marker(of: c))
        XCTAssertNotEqual(TranscriptRowCache.marker(of: a), TranscriptRowCache.marker(of: d))
    }

    /// The prefix signature must react to an `input` change in the sealed
    /// prefix (marker change → checkpoint rebuild → tool card un-stuck), and
    /// the grouped tool parts must carry the fresh input.
    func testPrefixSignatureReactsToInputChange() {
        let cache = TranscriptRowCache()
        func pair(input: JSONValue?) -> [MessageRecord] {
            let earlier = messageWith(state: ToolState(status: "running", title: nil, output: nil,
                                                       error: nil, input: input, time: nil))
            let secondTool = Part(id: "p2", type: "tool", text: nil, tool: "bash",
                                  state: ToolState(status: "completed", title: nil, output: nil,
                                                   error: nil, input: nil, time: nil))
            var sealed = earlier
            sealed.parts.append(secondTool)
            let tail = messageWith(state: ToolState(status: "completed", title: nil, output: nil,
                                                    error: nil, input: nil, time: nil))
            return [sealed, tail]
        }

        let before = cache.rows(for: pair(input: json(#"{"command":"ls"}"#)), revision: 1)
        // Different top-level count → marker-visible. (A same-shape object
        // rewrite is the documented marker boundary: the cheap marker only
        // sees the top-level count, so the cached value survives until the
        // next structural change.)
        let after = cache.rows(for: pair(input: json(#"{"command":"ls -la","cwd":"."}"#)), revision: 2)

        XCTAssertEqual(before.count, after.count)
        let beforeInput = before[0].tools?.parts.first?.state?.input
        let afterInput = after[0].tools?.parts.first?.state?.input
        XCTAssertNotNil(beforeInput, "grouped tool part expected")
        XCTAssertNotEqual(
            beforeInput, afterInput,
            "the rebuilt decorations must carry the new tool input"
        )
    }

    // MARK: - StreamingReveal fast path

    /// Deterministic ratchet (BRIEF: "赢下来的结果写进棘轮"): while a reply
    /// streams, the sealed prefix is unchanged, so a frame must recompute
    /// zero per-message byte fingerprints. The regression this pins cost
    /// O(sealed bytes) per delta (~10.8 ms/frame at 500 messages in A/B).
    func testStreamingFrameComputesNoSealedFingerprints() {
        let cache = TranscriptRowCache()
        var messages = (0..<40).map { index in
            MessageRecord(
                info: MessageInfo(id: "m\(index)", role: index % 2 == 0 ? "user" : "assistant"),
                parts: [Part(id: "p\(index)", type: "text", text: "body \(index)")]
            )
        }
        _ = cache.rows(for: messages, revision: 1)
        XCTAssertEqual(cache.fingerprintsComputedLastCall, 39, "first call fingerprints the sealed prefix once")

        for frame in 2...30 {
            messages[messages.count - 1].parts[0].text = "body tail +\(frame)"
            _ = cache.rows(for: messages, revision: frame)
            XCTAssertEqual(
                cache.fingerprintsComputedLastCall, 0,
                "an unchanged sealed prefix must not be byte-scanned again (frame \(frame))"
            )
        }
    }

    @MainActor
    private func waitUntilFinished(
        _ reveal: StreamingReveal,
        timeout: TimeInterval
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !reveal.finished && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(reveal.finished, "typewriter stalled before reaching the full text")
    }

    /// Pure appends (the fast path) must land in `text` exactly as a full
    /// rebuild would.
    @MainActor
    func testRevealAppendMatchesRebuild() async throws {
        let reveal = StreamingReveal()
        let first = String(repeating: "增长文本", count: 20)
        reveal.update(target: first, isStreaming: true)
        reveal.update(target: first + "结尾", isStreaming: true)
        reveal.update(target: first + "结尾", isStreaming: false)
        try await waitUntilFinished(reveal, timeout: 10)
        XCTAssertEqual(reveal.text, first + "结尾")
    }

    /// A reverted (shorter) tail clamps in place and never replays.
    @MainActor
    func testRevealShrinkClampsInPlace() async throws {
        let reveal = StreamingReveal()
        let long = String(repeating: "先显示很长的一段内容。", count: 4)
        reveal.update(target: long, isStreaming: true)
        try await waitUntilFinished(reveal, timeout: 5)
        XCTAssertEqual(reveal.text, long)

        let shorter = "服务端改写了这一段。"
        reveal.update(target: shorter, isStreaming: true)
        XCTAssertEqual(reveal.text, shorter)
        reveal.update(target: shorter, isStreaming: false)
        try await waitUntilFinished(reveal, timeout: 3)
        XCTAssertEqual(reveal.text, shorter)
    }

    /// A same-length rewrite is not mistaken for an append.
    @MainActor
    func testRevealSameLengthRewriteRebuilds() async throws {
        let reveal = StreamingReveal()
        reveal.update(target: "aaaa", isStreaming: true)
        reveal.update(target: "bbbb", isStreaming: true)
        reveal.update(target: "bbbb", isStreaming: false)
        try await waitUntilFinished(reveal, timeout: 3)
        XCTAssertEqual(reveal.text, "bbbb")
    }
}

import Foundation

/// Prefix/tail splitting for a partially streamed reply, kept as pure,
/// unit-tested logic.
///
/// NOTE (2026-12): the live bubble no longer uses this split. Streaming now
/// renders the whole in-progress reply as one plain-text block (`isLive` in
/// `StreamingTextView`) and hands off to the full Markdown renderer once the
/// run ends — see `MessageBubbleView`. `split` / `liveTailText` / `displaySplit`
/// therefore have no production caller today; they remain for reference and
/// their tests. `shouldTypewrite` is still used (it decides which row types).
enum StreamRenderText {
    struct Split {
        let stablePrefix: String
        let liveTail: String
    }

    static func split(_ text: String) -> Split {
        guard !text.isEmpty else {
            return Split(stablePrefix: "", liveTail: "")
        }

        let lines = Array(text.split(separator: "\n", omittingEmptySubsequences: false))
        var openFenceStart: Int?
        var openFenceLength = 0
        var lastCompleteFence: Int?
        for (index, rawLine) in lines.enumerated() {
            guard let fence = markdownFence(rawLine) else { continue }
            if openFenceStart != nil {
                guard fence.length >= openFenceLength, fence.info.isEmpty else { continue }
                openFenceStart = nil
                openFenceLength = 0
                lastCompleteFence = index
            } else {
                openFenceStart = index
                openFenceLength = fence.length
            }
        }

        var boundary: Int
        if let fenceStart = openFenceStart {
            boundary = fenceStart
        } else if lastCompleteFence == lines.count - 1 {
            // The reply currently ends on the closing fence. Keep that line in
            // the stable prefix; leaving it in the live tail rendered a second
            // stray "```" below the code block.
            boundary = lines.count
        } else {
            boundary = lines.count - 1
        }
        boundary = max(0, boundary)

        var prefixParts: [Substring] = []
        if boundary > 0 {
            prefixParts = Array(lines.prefix(boundary))
            while prefixParts.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
                prefixParts.removeLast()
            }
        }
        let stablePrefix = prefixParts.isEmpty
            ? ""
            : prefixParts.joined(separator: "\n") + "\n"
        let liveTail = lines.dropFirst(prefixParts.count).joined(separator: "\n")
        return Split(stablePrefix: stablePrefix, liveTail: liveTail)
    }

    /// Plain-text tail for the live bubble. While the typewriter is still
    /// revealing glyphs the caret is appended to the tail itself; a caret on
    /// its own line only appears when the tail is empty (e.g. the reply
    /// currently ends on a completed code fence).
    static func liveTailText(_ split: Split, showCaret: Bool) -> String {
        let tail = split.liveTail
        guard showCaret else { return tail }
        return tail + "▍"
    }

    /// Display split for a bubble. While the reply is live the last line stays
    /// plain text (unfinished markup must not repaint the bubble); once it is
    /// finished the whole text is stable so its final line still gets inline
    /// Markdown styling.
    static func displaySplit(_ text: String, isLive: Bool) -> Split {
        guard !isLive else { return split(text) }
        guard !text.isEmpty else { return Split(stablePrefix: "", liveTail: "") }
        return Split(stablePrefix: text.hasSuffix("\n") ? text : text + "\n", liveTail: "")
    }

    /// Whether a transcript row is the live tail that should type itself out.
    /// `isSending` flips true the moment the user submits, before the server
    /// has appended the new user message, so checking "last row" alone made
    /// the previous finished reply replay its whole typewriter pass.
    static func shouldTypewrite(_ message: MessageRecord, isSending: Bool, isLast: Bool) -> Bool {
        isSending
            && isLast
            && message.info.role == "assistant"
            && message.info.time?.completed == nil
    }
}

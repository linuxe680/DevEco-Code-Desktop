import SwiftUI
import AppKit

/// Attributed text with every occurrence of `query` highlighted. Used for
/// ⌘F in-message emphasis on plain-text (user) parts; nil = no matches.
func highlightedAttributedString(_ text: String, query: String) -> AttributedString? {
    guard !query.isEmpty, text.localizedCaseInsensitiveContains(query) else { return nil }
    var hits: [Range<String.Index>] = []
    var searchStart = text.startIndex
    while searchStart < text.endIndex,
          let hit = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: searchStart..<text.endIndex) {
        hits.append(hit)
        searchStart = hit.upperBound
    }
    guard !hits.isEmpty else { return nil }
    var result = AttributedString()
    var cursor = text.startIndex
    for hit in hits {
        result += AttributedString(String(text[cursor..<hit.lowerBound]))
        var highlighted = AttributedString(String(text[hit]))
        highlighted.backgroundColor = Color.yellow.opacity(0.45)
        result += highlighted
        cursor = hit.upperBound
    }
    result += AttributedString(String(text[cursor...]))
    return result
}

enum MarkdownSegment: Equatable {
    case text(String)
    case code(lang: String, code: String)
}

/// Streaming re-renders every visible bubble on each delta flush; these
/// caches keep per-frame work proportional to the changed message instead of
/// the whole visible transcript.
final class CachedBox<Value> {
    let value: Value
    init(_ value: Value) { self.value = value }
}

enum MarkdownCache {
    static let segments = NSCache<NSString, CachedBox<[MarkdownSegment]>>()
    static let proseBlocks = NSCache<NSString, CachedBox<[MarkdownProseBlock]>>()
    static let inline = NSCache<NSString, CachedBox<AttributedString>>()
    /// Streaming parts change the full content on every delta. Caching every
    /// prefix kept all intermediate versions alive for the lifetime of the
    /// app — the main source of "长会话越聊越占内存" reports.
    static let maxCacheableContent = 16 * 1024

    static func configure() {
        segments.countLimit = 256
        segments.totalCostLimit = 16 * 1024 * 1024
        proseBlocks.countLimit = 256
        proseBlocks.totalCostLimit = 16 * 1024 * 1024
        inline.countLimit = 512
        inline.totalCostLimit = 32 * 1024 * 1024
    }

    static func key(_ parts: String...) -> NSString {
        parts.joined(separator: "|") as NSString
    }

    static func isCacheable(_ text: String) -> Bool {
        text.utf8.count <= maxCacheableContent
    }

    /// NSCache `totalCostLimit` is in bytes, but caching a parsed
    /// `[MarkdownSegment]` / `AttributedString` retains several times its source
    /// UTF-8 size (runs, attributes, index storage). Charging the raw byte count
    /// let the cache hold far more real memory than the nominal limit, which is
    /// the real cause of "memory grows the longer the chat runs". Charge a
    /// conservative multiple of the source size so the byte budget reflects
    /// what is actually resident.
    static func estimatedCost(_ text: String) -> Int {
        max(1, text.utf8.count * 3)
    }

    /// Drops every parsed-markdown cache. Called on system memory pressure: an
    /// app left open across a long session otherwise keeps the nominal 64 MB of
    /// parsed segments/blocks/inline runs resident even when idle.
    static func purge() {
        segments.removeAllObjects()
        proseBlocks.removeAllObjects()
        inline.removeAllObjects()
    }
}

/// Drops every render-side cache (parsed markdown, highlighted code, decoded
/// images, colorized diffs). One entry point so the memory-pressure handler and
/// its tests agree on exactly what gets released; a new cache should be added
/// here when introduced.
func purgeRenderCaches() {
    MarkdownCache.purge()
    CodeHighlighter.purge()
    ImageCache.purge()
    DiffColorizer.purge()
}

/// Test hooks: NSCache returns the same box object on a hit, so tests can
/// verify the cache contract without timing thresholds or private mirrors.
func markdownSegmentsCacheToken(for content: String) -> AnyObject? {
    MarkdownCache.segments.object(forKey: content as NSString)
}

func markdownProseBlocksCacheToken(for text: String) -> AnyObject? {
    MarkdownCache.proseBlocks.object(forKey: text as NSString)
}

struct MarkdownFence {
    let length: Int
    let info: String
}

/// CommonMark allows up to three leading spaces before a fence. Returns the
/// fence length and info string, or nil for a normal line.
func markdownFence(_ line: Substring) -> MarkdownFence? {
    var rest = line
    var indent = 0
    while indent < 3, rest.first == " " {
        rest = rest.dropFirst()
        indent += 1
    }
    guard rest.first == "`" else { return nil }
    let ticks = rest.prefix(while: { $0 == "`" }).count
    guard ticks >= 3 else { return nil }
    let info = rest.dropFirst(ticks).trimmingCharacters(in: .whitespaces)
    return MarkdownFence(length: ticks, info: info)
}

/// Splits assistant output into prose and fenced code blocks. An unterminated
/// fence (mid-stream) renders its tail as code, so the block appears styled
/// immediately instead of flashing as plain text.
func parseMarkdownSegments(_ content: String) -> [MarkdownSegment] {
    let cacheKey = content as NSString
    if let cached = MarkdownCache.segments.object(forKey: cacheKey)?.value {
        return cached
    }
    var segments: [MarkdownSegment] = []
    var textLines: [String] = []
    var codeLines: [String] = []
    var currentLang = ""
    var openFenceLength = 0

    for line in content.split(separator: "\n", omittingEmptySubsequences: false) {
        let line = String(line)
        let fence = markdownFence(line[...])
        if openFenceLength == 0, let fence {
            if !textLines.isEmpty {
                segments.append(.text(textLines.joined(separator: "\n")))
                textLines = []
            }
            openFenceLength = fence.length
            currentLang = fence.info
            codeLines = []
        } else if openFenceLength > 0, let fence,
                  fence.length >= openFenceLength, fence.info.isEmpty {
            // Closing fences are Markdown structure, not part of the source
            // snippet. Keep them out of the rendered code, copied answer,
            // highlighter cache and Markdown export.
            segments.append(.code(lang: currentLang, code: codeLines.joined(separator: "\n")))
            openFenceLength = 0
            currentLang = ""
            codeLines = []
        } else if openFenceLength > 0 {
            codeLines.append(line)
        } else {
            textLines.append(line)
        }
    }
    if openFenceLength > 0 {
        segments.append(.code(lang: currentLang, code: codeLines.joined(separator: "\n")))
    } else if !textLines.isEmpty {
        segments.append(.text(textLines.joined(separator: "\n")))
    }
    if MarkdownCache.isCacheable(content) {
        MarkdownCache.segments.setObject(
            CachedBox(segments), forKey: cacheKey,
            cost: MarkdownCache.estimatedCost(content)
        )
    }
    return segments
}

enum MarkdownProseBlock: Equatable {
    case paragraph(String)
    case heading(level: Int, text: String)
    case bullet(String)
    case numbered(number: Int, text: String)
    case quote(String)
    case systemNotice(String)
    case divider
}

/// A narrow set of model-generated bookkeeping lines. They are not user prose
/// and should not inherit the answer's body typography. Keep this conservative:
/// unknown lines stay normal paragraphs.
private func isSystemNoticeLine(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    // Model-change notices are emitted verbatim as a whole line. Anchoring to
    // the start prevents an ordinary reply that mentions "model changed"
    // mid-sentence from being swallowed.
    if trimmed.hasPrefix("模型已从") || trimmed.lowercased().hasPrefix("model changed") {
        return true
    }
    // Every other notice carries a decorative prefix. Requiring it is what
    // keeps prose such as "When searching for files (e.g. in Sources)…" and
    // code lines such as `print("reading config (debug)")` intact.
    //
    // `# ` is ordinary Markdown H1 syntax, so it only qualifies for the
    // memory/skill notices that actually use it. Matching the generic verbs
    // under `# ` deleted real headings — "# Reading files (quick start)" and
    // "# Searching (regex)" vanished from the answer, the copy buffer and the
    // Markdown export.
    let memoryMarkers = ["recalled ", "remembered ", "loaded skill ", "using skill "]
    let genericMarkers = ["reading ", "searching ", "fetched "]

    let body: String
    let markers: [String]
    if trimmed.hasPrefix("💡 ") {
        body = String(trimmed.dropFirst("💡 ".count))
        markers = memoryMarkers + genericMarkers
    } else if trimmed.hasPrefix("# ") {
        body = String(trimmed.dropFirst(2))
        markers = memoryMarkers
    } else {
        return false
    }
    let lowered = body.lowercased()
    guard markers.contains(where: { lowered.hasPrefix($0) }) else { return false }
    return lowered.contains("(") && lowered.contains(")")
}

/// Drops bookkeeping lines such as "💡 Recalled … (project)" while keeping
/// the real answer that follows them in the same text part. Fenced code is
/// traversed with the same rule as `parseMarkdownSegments` and never filtered:
/// a code sample may legitimately contain a line that looks like a notice.
func removingSystemNoticeLines(_ text: String) -> String {
    var inCode = false
    var kept: [String] = []
    for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
        let line = String(rawLine)
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if markdownFence(trimmed[...]) != nil {
            // Fence lines are Markdown structure, not notice text: keep them
            // so the renderer, copy-as-Markdown and the exporter still see a
            // code block. Dropping them here meant any reply that also carried
            // a bookkeeping notice ("💡 Recalled …") lost its fences and the
            // snippet degraded to plain paragraphs.
            inCode.toggle()
            kept.append(line)
            continue
        }
        if inCode || !isSystemNoticeLine(trimmed) {
            kept.append(line)
        }
    }
    return kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Cheap pre-test for `visiblePartText`: true only when the text could hold a
/// bookkeeping line. The slow path splits, trims and lowercases every line —
/// for a 9 KB reply that is hundreds of allocations, paid again on every
/// streaming frame for every visible bubble. Most replies contain no notice at
/// all, so this rejects them with a couple of substring scans.
private func mayContainSystemNotice(_ text: String) -> Bool {
    if text.contains("模型已从") || text.localizedCaseInsensitiveContains("model changed") {
        return true
    }
    // A marked notice always starts with one of these decorative prefixes.
    return text.contains("💡") || text.contains("# ")
}

/// Only assistant output carries model bookkeeping lines. User prompts are
/// verbatim: a prompt like "searching for X (in src)" must never be mistaken
/// for a notice and filtered down to an empty bubble.
func visiblePartText(_ text: String, useMarkdown: Bool) -> String {
    guard useMarkdown else {
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard mayContainSystemNotice(text) else {
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let cleaned = removingSystemNoticeLines(text)
    return cleaned
        .split(separator: "\n", omittingEmptySubsequences: false)
        .filter { !isModelChangeNotice(String($0.trimmingCharacters(in: .whitespaces))) }
        .joined(separator: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

func systemNoticeText(_ text: String) -> String {
    text
        .replacingOccurrences(of: "💡 ", with: "")
        .replacingOccurrences(of: "# ", with: "")
}

func isModelChangeNotice(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    return trimmed.hasPrefix("模型已从") || trimmed.lowercased().hasPrefix("model changed")
}

/// Test hook exposing the notice-line classifier without going through the
/// full string pipeline. The classifier is private because callers should use
/// `visiblePartText` / `removingSystemNoticeLines`.
func isSystemNoticeLineForTesting(_ text: String) -> Bool {
    isSystemNoticeLine(text)
}

/// Splits prose into headings, lists, quotes, and paragraphs. Inline styling
/// (bold/italic/inline code) is still delegated to AttributedString.
func parseMarkdownProseBlocks(_ text: String) -> [MarkdownProseBlock] {
    let cacheKey = text as NSString
    if let cached = MarkdownCache.proseBlocks.object(forKey: cacheKey)?.value {
        return cached
    }
    var blocks: [MarkdownProseBlock] = []
    var paragraphLines: [String] = []

    func flushParagraph() {
        let paragraph = paragraphLines
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !paragraph.isEmpty {
            blocks.append(.paragraph(paragraph))
        }
        paragraphLines = []
    }

    for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
        let line = String(rawLine)
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            flushParagraph()
            continue
        }
        if trimmed == "---" || trimmed == "***" || trimmed == "___" {
            flushParagraph()
            blocks.append(.divider)
            continue
        }

        let hashes = trimmed.prefix(while: { $0 == "#" })
        if (1...6).contains(hashes.count) {
            let rest = trimmed.dropFirst(hashes.count)
            if rest.first?.isWhitespace == true {
                let heading = String(rest).trimmingCharacters(in: .whitespaces)
                if !heading.isEmpty {
                    flushParagraph()
                    blocks.append(.heading(level: hashes.count, text: heading))
                    continue
                }
            }
        }

        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
            flushParagraph()
            blocks.append(.bullet(String(trimmed.dropFirst(2))))
            continue
        }

        let pieces = trimmed.split(separator: " ", maxSplits: 1)
        if pieces.count == 2 {
            let marker = pieces[0]
            let numeric = marker.dropLast()
            let validMarker = marker.hasSuffix(".") || marker.hasSuffix(")")
            if validMarker, let number = Int(numeric) {
                flushParagraph()
                blocks.append(.numbered(number: number, text: String(pieces[1])))
                continue
            }
        }

        if trimmed.hasPrefix(">") {
            flushParagraph()
            let quote = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            if !quote.isEmpty {
                blocks.append(.quote(quote))
            }
            continue
        }

        if isSystemNoticeLine(trimmed) { continue }

        paragraphLines.append(trimmed)
    }

    flushParagraph()
    if MarkdownCache.isCacheable(text) {
        MarkdownCache.proseBlocks.setObject(
            CachedBox(blocks), forKey: cacheKey,
            cost: MarkdownCache.estimatedCost(text)
        )
    }
    return blocks
}

/// Renders assistant prose with readable block formatting, and fenced blocks
/// as horizontally scrollable code cards.
struct MarkdownContentView: View {
    let content: String
    /// When set (⌘F active), prose segments highlight the matches.
    var searchQuery: String = ""

    var body: some View {
        let segments = parseMarkdownSegments(content)
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                switch segment {
                case .text(let text):
                    MarkdownProseView(text: text, highlightQuery: searchQuery)
                case .code(let lang, let code):
                    CodeBlockView(lang: lang, code: code)
                }
            }
        }
    }
}

private struct MarkdownProseView: View {
    let text: String
    var highlightQuery: String = ""

    @AppStorage(AppSettings.Keys.chatFontSize)
    private var chatFontSize = 14.0

    private var bodySize: CGFloat {
        ChatTypography.body(chatFontSize)
    }

    private var blockSpacing: CGFloat {
        max(5, bodySize * 0.42)
    }

    var body: some View {
        let blocks = parseMarkdownProseBlocks(text)
        VStack(alignment: .leading, spacing: blockSpacing) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownProseBlock) -> some View {
        switch block {
        case .paragraph(let text):
            inlineText(text, size: bodySize)
        case .heading(let level, let text):
            inlineText(
                text,
                size: ChatTypography.heading(chatFontSize, level: min(level, 3)),
                weight: .semibold
            )
            .padding(.top, level == 1 ? 3 : 1)
        case .bullet(let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("•")
                    .font(.system(size: bodySize, weight: .semibold))
                    .foregroundStyle(.secondary)
                inlineText(text, size: bodySize)
            }
            .padding(.leading, 3)
        case .numbered(let number, let text):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text("\(number).")
                    .font(.system(size: bodySize, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(minWidth: max(18, bodySize * 1.25), alignment: .trailing)
                inlineText(text, size: bodySize)
            }
        case .quote(let text):
            inlineText(text, size: bodySize)
                .foregroundStyle(.secondary)
                .padding(.leading, 10)
                .padding(.vertical, 2)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(Color.accentColor.opacity(0.35))
                        .frame(width: 2)
                }
        case .systemNotice:
            EmptyView()
        case .divider:
            Divider()
                .padding(.vertical, 2)
        }
    }

    private func inlineText(
        _ text: String,
        size: CGFloat,
        weight: Font.Weight = .regular
    ) -> some View {
        Group {
            if !highlightQuery.isEmpty,
               let highlighted = highlightedAttributedString(text, query: highlightQuery) {
                Text(highlighted)
                    .tracking(ChatTypography.tracking)
            } else if let attributed = cachedInline(text, size: size, weight: weight) {
                Text(attributed)
                    .tracking(ChatTypography.tracking)
            } else {
                Text(text)
                    .tracking(ChatTypography.tracking)
            }
        }
        .font(.system(size: size, weight: weight))
        .lineSpacing(ChatTypography.lineSpacing(chatFontSize))
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Identical paragraphs across renders hit the cache; only the streaming
    /// bubble's tail paragraph re-parses per flush.
    private func cachedInline(
        _ text: String,
        size: CGFloat,
        weight: Font.Weight
    ) -> AttributedString? {
        let key = MarkdownCache.key("\(size)", "\(weight)", text)
        if let cached = MarkdownCache.inline.object(forKey: key)?.value {
            return cached
        }
        guard var attributed = try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) else { return nil }
        styleInlineCode(&attributed, size: size)
        if MarkdownCache.isCacheable(text) {
            MarkdownCache.inline.setObject(
                CachedBox(attributed), forKey: key,
                cost: MarkdownCache.estimatedCost(text)
            )
        }
        return attributed
    }

    /// Codex-like inline richness: backticked tokens render on a subtle chip
    /// tint with monospaced digits — file names, flags, and code refs pop out
    /// of prose without switching to a full code block.
    ///
    /// `size` is the surrounding text size (body *or* heading). Using the
    /// body size here made inline code and bold inside an H2 render smaller
    /// than the heading it belongs to.
    private func styleInlineCode(_ attributed: inout AttributedString, size: CGFloat) {
        var styled = AttributedString()
        let runs = Array(attributed.runs)
        for run in runs {
            let range = run.range
            var chunk = AttributedString(attributed[range])
            if run.inlinePresentationIntent?.contains(.code) == true {
                chunk.font = .system(size: size - 1.5, weight: .medium, design: .monospaced)
                chunk.foregroundColor = .accentColor
                chunk.backgroundColor = Color.accentColor.opacity(0.10)
            } else if run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true {
                chunk.font = .system(size: size, weight: .bold)
                chunk.foregroundColor = .primary
            } else if run.inlinePresentationIntent?.contains(.emphasized) == true {
                chunk.font = .system(size: size, weight: .regular, design: .serif)
                chunk.foregroundColor = .secondary
            }
            styled.append(chunk)
        }
        attributed = styled
    }
}

private struct CodeBlockView: View {
    let lang: String
    let code: String

    @AppStorage(AppSettings.Keys.chatFontSize)
    private var chatFontSize = 14.0

    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(lang.isEmpty ? NSLocalizedString("code", comment: "code block fallback label") : lang)
                    .font(.system(size: ChatTypography.meta(chatFontSize), weight: .medium))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Spacer()
                Button {
                    copyCode()
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: ChatTypography.meta(chatFontSize)))
                }
                .buttonStyle(.plain)
                .foregroundStyle(copied ? Color.primary : Color.secondary)
                .help(NSLocalizedString("Copy code", comment: ""))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Divider()

            ScrollView(.horizontal, showsIndicators: false) {
                Text(CodeHighlighter.highlight(code, language: lang))
                    .font(.system(
                        size: ChatTypography.code(chatFontSize),
                        weight: .regular,
                        design: .monospaced
                    ))
                    .lineSpacing(max(1, ChatTypography.lineSpacing(chatFontSize) * 0.35))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(10)
            }
        }
        .background(Theme.subtleFill)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Theme.softStroke)
        )
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private func copyCode() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        copied = true
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

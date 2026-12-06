import SwiftUI

/// How a tool's `state.output` should be drawn.
///
/// Tool output is raw text, but the transcript used to push all of it through
/// the Markdown prose pipeline. That turned `# comments` in a Read result into
/// H1 headings, `- old line` in a git diff into bullets, and `---` into a
/// divider — the characters survived, the structure did not.
enum ToolOutputKind: Equatable {
    /// Unified diff: colorize `+`/`-` lines instead of parsing them as Markdown.
    case diff
    /// Terminal output or file contents: monospaced, never Markdown-parsed.
    case raw
    /// Prose (web fetch, memory, task summaries): keep the Markdown pipeline.
    case markdown
}

/// Pure classification so it can be unit-tested without a view.
enum ToolOutputClassifier {
    /// Tools whose output is a terminal stream or a file body. Matched on the
    /// exact names `Theme.toolName` already knows about, plus the `fs-`-style
    /// variants some server builds emit.
    private static let rawToolNames: Set<String> = [
        "bash", "shell", "terminal", "exec", "command",
        "read", "grep", "glob", "list", "find", "ls",
        "write", "edit", "patch", "apply-patch",
    ]

    /// Tools that return authored prose and must keep Markdown rendering.
    private static func isProseTool(_ name: String) -> Bool {
        name.hasPrefix("memory-") || name.hasPrefix("todo") || name.hasPrefix("web")
            || name == "read-image" || name == "task" || name == "question"
            || name == "skill" || name == "code-search"
    }

    static func prefersRaw(_ tool: String?) -> Bool {
        guard let tool, !tool.isEmpty else { return false }
        let name = tool.lowercased().replacingOccurrences(of: "_", with: "-")
        if isProseTool(name) { return false }
        if rawToolNames.contains(name) { return true }
        // Prefixed variants ("fs-read", "code-edit") keep terminal rendering.
        for suffix in ["-read", "-grep", "-glob", "-list", "-bash", "-shell",
                       "-edit", "-write", "-patch", "-find", "-ls"] {
            if name.hasSuffix(suffix) { return true }
        }
        return false
    }

    /// A unified diff is recognizable without a tool name: either a hunk
    /// header, a `diff --git` preamble, or the `---`/`+++` file-header pair.
    ///
    /// Only the head of the output is inspected: diff markers live at the top
    /// (hunk headers, the `diff --git` preamble, the first file's header
    /// pair), and scanning the whole body made every streaming delta an O(N)
    /// pass over a growing string.
    static func looksLikeDiff(_ text: String) -> Bool {
        var sawOldHeader = false
        var sawNewHeader = false
        for line in text.prefix(8_192).split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("diff --git ") { return true }
            if line.hasPrefix("@@ -") || line.hasPrefix("@@@ ") { return true }
            if line.hasPrefix("--- ") { sawOldHeader = true }
            else if line.hasPrefix("+++ ") { sawNewHeader = true }
        }
        return sawOldHeader && sawNewHeader
    }

    static func kind(for output: String, tool: String?) -> ToolOutputKind {
        if looksLikeDiff(output) { return .diff }
        if prefersRaw(tool) { return .raw }
        return .markdown
    }
}

/// Draws one tool result. Terminal and diff output is sliced before layout:
/// rendering a 40k-line build log as a single `Text` freezes the window.
/// Markdown prose keeps the Markdown pipeline, but it is sliced with the same
/// line ceiling: the pipeline's 16KB cache gate only decides *whether an
/// entry is cached* — it is not a parse limit, so an uncached multi-hundred-KB
/// fetch result would otherwise be re-parsed in full on every streaming delta.
struct ToolOutputView: View {
    let tool: String?
    let output: String
    var showsCopyAction = true

    @AppStorage(AppSettings.Keys.chatFontSize)
    private var chatFontSize = 14.0

    @State private var showAll = false

    /// Lines shown before the user asks for the rest.
    static let collapsedLineLimit = 400
    /// Ceiling even after "Show all" — a huge log should stay inspectable, not
    /// re-freeze the transcript.
    static let hardLineLimit = 5_000
    /// A single minified/base64 line makes `fixedSize(horizontal:)` build an
    /// enormous canvas, so such output wraps instead of scrolling sideways.
    static let wrapThreshold = 3_000

    struct Slice: Equatable {
        let text: String
        let hiddenLines: Int
        let longestLine: Int
    }

    private var kind: ToolOutputKind {
        ToolOutputClassifier.kind(for: output, tool: tool)
    }

    /// Slices on newlines, preserving empty lines so the visible prefix is
    /// byte-identical to the original.
    ///
    /// The line count is derived from a single pass over the UTF-8 bytes and
    /// the split stops at `limit`. Splitting the whole string into an array of
    /// substrings first allocated one entry per line on every render — the very
    /// cost this view exists to avoid for a long build log.
    static func slice(_ text: String, limit: Int) -> Slice {
        let endsWithNewline = text.hasSuffix("\n")
        guard limit > 0 else {
            return Slice(text: text, hiddenLines: 0, longestLine: longestLine(of: text))
        }
        // Fast line count: one byte pass, no substring allocations. A trailing
        // newline terminates the last line — it does not start a phantom one
        // (terminal and Read output almost always end with `\n`, and counting
        // it used to report "… 1 more lines" for a fully-shown output).
        var newlineCount = 0
        for byte in text.utf8 where byte == UInt8(ascii: "\n") { newlineCount += 1 }
        let lineCount = newlineCount + (endsWithNewline ? 0 : 1)
        guard lineCount > limit else {
            return Slice(text: text, hiddenLines: 0, longestLine: longestLine(of: text))
        }
        let visible = text
            .split(separator: "\n", maxSplits: limit, omittingEmptySubsequences: false)
            .prefix(limit)
        let longest = visible.reduce(0) { max($0, $1.utf8.count) }
        var slicedText = visible.joined(separator: "\n")
        // Keep the slice byte-identical to the original prefix: a trailing
        // newline is part of the shown content, not an extra hidden line.
        if endsWithNewline { slicedText += "\n" }
        return Slice(
            text: slicedText,
            hiddenLines: lineCount - limit,
            longestLine: longest
        )
    }

    /// Longest line in bytes, single pass without materializing substrings.
    private static func longestLine(of text: String) -> Int {
        var longest = 0
        var current = 0
        for byte in text.utf8 {
            if byte == UInt8(ascii: "\n") {
                longest = max(longest, current)
                current = 0
            } else {
                current += 1
            }
        }
        return max(longest, current)
    }

    private var slice: Slice {
        Self.slice(output, limit: showAll ? Self.hardLineLimit : Self.collapsedLineLimit)
    }

    var body: some View {
        let sliced = slice
        return Group {
            switch kind {
            case .diff:
                codeSurface(Text(DiffColorizer.attributed(for: sliced.text)), sliced: sliced)
            case .raw:
                codeSurface(Text(sliced.text), sliced: sliced)
            case .markdown:
                // Prose keeps the Markdown pipeline, but with the same line
                // ceiling as raw/diff: beyond the cache gate every delta would
                // otherwise re-parse the full body on the main thread. It
                // still needs the copy action: the previous renderer attached
                // one to every tool result, and dropping it here silently
                // removed the only way to copy a web-fetch / task / memory
                // body.
                VStack(alignment: .leading, spacing: 6) {
                    MarkdownContentView(content: sliced.text)
                    overflowFooter(hidden: sliced.hiddenLines)
                }
            }
        }
    }

    /// Monospaced surface shared by raw and diff output.
    private func codeSurface(_ text: Text, sliced: Slice) -> some View {
        // Wrapping has to happen *outside* the horizontal scroll view. Inside
        // it the proposed width is unbounded, so neither `fixedSize(horizontal:
        // false)` nor `frame(maxWidth:)` can constrain a line — the guard was
        // inert and a minified JSON still built a canvas thousands of points
        // wide, which is exactly the freeze it was meant to prevent.
        let wraps = sliced.longestLine > Self.wrapThreshold
        let styled = text
            .font(.system(
                size: ChatTypography.code(chatFontSize),
                weight: .regular,
                design: .monospaced
            ))
            .lineSpacing(max(1, ChatTypography.lineSpacing(chatFontSize) * 0.35))
            .textSelection(.enabled)

        return VStack(alignment: .leading, spacing: 6) {
            Group {
                if wraps {
                    styled
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        styled
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(10)
                    }
                }
            }
            .background(Theme.refinedSurfaceFill)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Theme.refinedSurfaceStroke)
            )

            overflowFooter(hidden: sliced.hiddenLines)
        }
    }

    private func overflowFooter(hidden: Int) -> some View {
        HStack(spacing: 8) {
            if hidden > 0 {
                if showAll {
                    // At the hard cap there is no "Show all" left to offer.
                    // Saying "…N more lines" without a button looked like a
                    // bug; state the truncation instead of inviting a click
                    // that cannot happen.
                    Text(String(
                        format: NSLocalizedString(
                            "… %d more lines not shown (limit %d)",
                            comment: "tool output truncated at the hard cap"
                        ),
                        hidden,
                        Self.hardLineLimit
                    ))
                    .font(.system(size: ChatTypography.micro(chatFontSize)))
                    .foregroundStyle(.secondary)
                } else {
                    Text(String(
                        format: NSLocalizedString("… %d more lines", comment: "tool output overflow"),
                        hidden
                    ))
                    .font(.system(size: ChatTypography.micro(chatFontSize)))
                    .foregroundStyle(.secondary)

                    Button(NSLocalizedString("Show all", comment: "tool output overflow")) {
                        showAll = true
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: ChatTypography.micro(chatFontSize), weight: .medium))
                    .foregroundStyle(Color.accentColor)
                }
            }
            Spacer(minLength: 0)

            if showsCopyAction {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(output, forType: .string)
                } label: {
                    Label(NSLocalizedString("Copy", comment: ""), systemImage: "doc.on.doc")
                        .font(.system(size: ChatTypography.micro(chatFontSize)))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
    }
}

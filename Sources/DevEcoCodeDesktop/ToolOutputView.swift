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
    static func looksLikeDiff(_ text: String) -> Bool {
        var sawOldHeader = false
        var sawNewHeader = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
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
/// Markdown prose is left whole — it is already parsed into blocks and the
/// Markdown pipeline caps its own cache entries.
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
    static func slice(_ text: String, limit: Int) -> Slice {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > limit, limit > 0 else {
            let longest = lines.reduce(0) { max($0, $1.utf8.count) }
            return Slice(text: text, hiddenLines: 0, longestLine: longest)
        }
        let longest = lines.prefix(limit).reduce(0) { max($0, $1.utf8.count) }
        return Slice(
            text: lines.prefix(limit).joined(separator: "\n"),
            hiddenLines: lines.count - limit,
            longestLine: longest
        )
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
                MarkdownContentView(content: output)
            }
        }
    }

    /// Monospaced surface shared by raw and diff output.
    private func codeSurface(_ text: Text, sliced: Slice) -> some View {
        let wraps = sliced.longestLine > Self.wrapThreshold
        return VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                text
                    .font(.system(
                        size: ChatTypography.code(chatFontSize),
                        weight: .regular,
                        design: .monospaced
                    ))
                    .lineSpacing(max(1, ChatTypography.lineSpacing(chatFontSize) * 0.35))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: !wraps, vertical: false)
                    .frame(maxWidth: wraps ? .infinity : nil, alignment: .leading)
                    .padding(10)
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
                Text(String(
                    format: NSLocalizedString("… %d more lines", comment: "tool output overflow"),
                    hidden
                ))
                .font(.system(size: ChatTypography.micro(chatFontSize)))
                .foregroundStyle(.secondary)

                if !showAll {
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

import Foundation

/// Builds a Markdown transcript from the session's messages. Pure function so
/// it is unit-testable; the caller writes the result to disk.
enum TranscriptExporter {
    static func markdown(session: Session, messages: [MessageRecord], exportedAt: Date = Date()) -> String {
        var lines: [String] = []
        lines.append("# \(headingText(session.displayTitle))")
        lines.append("")
        if let directory = session.directory {
            lines.append("- Project: \(inlineCode((directory as NSString).lastPathComponent))")
        }
        if let model = firstModel(messages) {
            lines.append("- Model: \(inlineCode(model))")
        }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.locale = Locale.current
        lines.append("- \(NSLocalizedString("Exported", comment: "export header")): \(formatter.string(from: exportedAt))")
        lines.append("")

        for message in messages {
            lines.append("---")
            lines.append("")
            let isUser = message.info.role == "user"
            let role = isUser
                ? NSLocalizedString("You", comment: "message role")
                : "DevEco"
            lines.append("## \(headingText(role))\(metaSuffix(message.info))")
            lines.append("")
            for part in message.parts {
                appendPart(part, escapePlainText: isUser, to: &lines)
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    /// Default name for the export save panel. Server titles can contain path
    /// separators, colons, newlines, control characters, an existing `.md`
    /// suffix, or enough CJK to exceed the filesystem's 255-byte limit.
    static func suggestedFilename(for session: Session) -> String {
        sanitizedFilename(session.displayTitle)
    }

    /// Internal for tests.
    static func sanitizedFilename(_ title: String) -> String {
        var name = title
        for separator in ["/", ":", "\\"] {
            name = name.replacingOccurrences(of: separator, with: "-")
        }
        name = name.unicodeScalars.map { scalar in
            if CharacterSet.newlines.contains(scalar)
                || CharacterSet.controlCharacters.contains(scalar) {
                return " "
            }
            return String(scalar)
        }.joined()
        name = name.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        while name.lowercased().hasSuffix(".md") {
            name = String(name.dropLast(3))
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }
        if name.isEmpty {
            name = NSLocalizedString("Session", comment: "fallback export filename")
        }

        // Cap by UTF-8 bytes while keeping whole Characters, so a CJK title
        // cannot exceed APFS's 255-byte name limit (200 leaves room for
        // ".md" and a possible duplicate suffix).
        var truncated = ""
        var byteCount = 0
        for character in name {
            let width = String(character).utf8.count
            if byteCount + width > 200 { break }
            truncated.append(character)
            byteCount += width
        }
        truncated = truncated
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        // The byte cap can land right after a ".md" that was not at the end
        // of the full title (e.g. "aaa….mdbbb" cut at 200 bytes). Strip it
        // again so the result is not "name.md.md".
        while truncated.lowercased().hasSuffix(".md") {
            truncated = String(truncated.dropLast(3))
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }
        if truncated.isEmpty {
            truncated = NSLocalizedString("Session", comment: "fallback export filename")
        }
        return truncated + ".md"
    }

    private static func firstModel(_ messages: [MessageRecord]) -> String? {
        messages
            .compactMap { record -> String? in
                guard let provider = record.info.providerID, let model = record.info.modelID else { return nil }
                return "\(provider)/\(model)"
            }
            .first
    }

    /// Internal for tests: the timestamp must adapt between seconds and
    /// milliseconds like `serverDate` (a seconds-granularity server would
    /// otherwise export 1970 timestamps).
    static func metaSuffix(_ info: MessageInfo) -> String {
        var pieces: [String] = []
        if let created = info.time?.created {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm"
            pieces.append(formatter.string(from: serverDate(milliseconds: created)))
        }
        if let cost = info.cost, cost > 0 {
            pieces.append(String(format: "$%.4f", cost))
        }
        return pieces.isEmpty ? "" : " (\(pieces.joined(separator: ", ")))"
    }

    private static func headingText(_ text: String) -> String {
        let singleLine = text.split(whereSeparator: { $0.isNewline }).joined(separator: " ")
        return escapeMarkdown(singleLine)
    }

    private static func escapeMarkdown(_ text: String) -> String {
        var escaped = text.replacingOccurrences(of: "\\", with: "\\\\")
        for marker in ["`", "*", "_", "[", "]", "#", "<", ">", "~", "|"] {
            escaped = escaped.replacingOccurrences(of: marker, with: "\\\(marker)")
        }
        // A leading list marker would be parsed as structure on export.
        let lines = escaped.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.map { line in
            var result = String(line)
            let trimmed = result.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("+ ") ||
               trimmed.hasPrefix("* ") || isNumberedListItem(trimmed) {
                // Take the leading whitespace directly. Deriving it from
                // `count - trimmed.count` also counted *trailing* whitespace,
                // so a list item with a trailing space got the escape
                // backslash inserted a few characters too far to the right.
                let indent = String(result.prefix(while: { $0 == " " || $0 == "\t" }))
                result = indent + "\\" + trimmed
            }
            return result
        }.joined(separator: "\n")
    }

    private static func isNumberedListItem(_ text: String) -> Bool {
        let digits = text.prefix(while: { $0.isNumber })
        return !digits.isEmpty && text.dropFirst(digits.count).hasPrefix(". ")
    }

    private static func inlineCode(_ text: String) -> String {
        var longestRun = 0
        var run = 0
        for character in text {
            if character == "`" { run += 1; longestRun = max(longestRun, run) } else { run = 0 }
        }
        let delimiter = String(repeating: "`", count: max(1, longestRun + 1))
        return "\(delimiter)\(text)\(delimiter)"
    }

    private static func appendPart(
        _ part: Part,
        escapePlainText: Bool,
        to lines: inout [String]
    ) {
        switch part.type {
        case "text":
            // Synthetic parts are the server's attachment/reminder context,
            // not something either side wrote in the conversation.
            guard !part.isInjected else { return }
            if let text = part.text {
                // Assistant output can carry bookkeeping lines ("💡 Recalled
                // …") that the transcript hides; an export must not leak
                // them back into the conversation.
                let visible = visiblePartText(text, useMarkdown: !escapePlainText)
                if !visible.isEmpty {
                    lines.append(escapePlainText ? escapeMarkdown(visible) : visible)
                    lines.append("")
                }
            }
        case "file":
            // Attachments used to fall through `default`, so an image-only
            // prompt exported as an empty section and a text+image message
            // lost the image entirely. Reuse the copy-path label so the
            // clipboard and the .md file describe an attachment the same way.
            guard !part.isInjected else { return }
            let line = MessageBubble.attachmentLine(
                filename: part.filename,
                mime: part.mime,
                url: part.url
            )
            guard !line.isEmpty else { return }
            lines.append("- 📎 \(escapeMarkdown(line))")
            lines.append("")
        case "reasoning":
            guard !part.isInjected else { return }
            // Reasoning shares the same bookkeeping-line filtering as visible
            // text, and raw HTML would let the model close <details> early.
            // `visiblePartText(useMarkdown:)` only strips the `💡 …` notice
            // lines in markdown mode, so filter them explicitly here — the
            // plain (non-markdown) mode would otherwise leak them into the
            // exported <details> block, unlike the text branch above.
            let cleaned = part.text.map { removingSystemNoticeLines($0) } ?? ""
            let visible = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            if !visible.isEmpty {
                let safe = visible.replacingOccurrences(
                    of: "</details>", with: "&lt;/details&gt;", options: .caseInsensitive
                )
                lines.append("<details><summary>\(NSLocalizedString("Thinking", comment: "export section"))</summary>")
                lines.append("")
                lines.append(safe)
                lines.append("")
                lines.append("</details>")
                lines.append("")
            }
        case "tool":
            guard !part.isInjected else { return }
            let status = part.state?.summary ?? ""
            let title = part.state?.title.map { " — \($0)" } ?? ""
            lines.append("> 🔨 **\(escapeMarkdown(Theme.toolName(part.tool)))** \(escapeMarkdown(status))\(escapeMarkdown(title))")
            lines.append("")
        default:
            break
        }
    }
}

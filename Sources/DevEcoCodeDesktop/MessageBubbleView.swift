import SwiftUI
import AppKit

/// Owns the one floating detail panel shown above the transcript. Keeping
/// this at ChatView level guarantees that expanding a second Thinking or
/// Execution section switches the panel instead of stacking overlapping
/// overlays, and keeps the panel inside the main window's accessibility tree.
final class TranscriptDetailCoordinator: ObservableObject {
    struct Presentation: Identifiable {
        let id: String
        let title: String
        let thinkingText: String?
        let toolParts: [Part]
        let toolContext: ToolCardContext
    }

    @Published var presentation: Presentation?

    func toggle(_ presentation: Presentation) {
        if self.presentation?.id == presentation.id {
            self.presentation = nil
        } else {
            self.presentation = presentation
        }
    }

    func dismiss() {
        presentation = nil
    }

    func isPresenting(_ id: String) -> Bool {
        presentation?.id == id
    }

    func updateThinking(id: String, text: String) {
        guard let current = presentation,
              current.id == id,
              current.thinkingText != nil else { return }
        presentation = Presentation(
            id: current.id,
            title: current.title,
            thinkingText: text,
            toolParts: current.toolParts,
            toolContext: current.toolContext
        )
    }

    func updateTools(
        id: String,
        title: String,
        parts: [Part],
        context: ToolCardContext
    ) {
        guard let current = presentation,
              current.id == id,
              current.thinkingText == nil else { return }
        presentation = Presentation(
            id: current.id,
            title: title,
            thinkingText: nil,
            toolParts: parts,
            toolContext: context
        )
    }
}

/// Single source of truth for the transcript's hover action bar.
///
/// `MessageBubble` is `Equatable`, and its action closures are deliberately
/// excluded from equality so a keystroke does not re-evaluate every visible
/// row. That made closures which captured `@State` values go stale: a row
/// could keep an old `hoveredMessageID` and clear or set the wrong selection.
/// This coordinator is a stable reference, and all of its methods read the
/// current value, so every generated closure behaves identically.
@MainActor
final class MessageActionsCoordinator: ObservableObject {
    @Published private(set) var hoveredMessageID: String?

    private var pendingExitIDs = Set<String>()
    private var exitWorkItems: [String: DispatchWorkItem] = [:]
    private var isPointerInsideTranscript = false

    func setHover(_ inside: Bool, for id: String) {
        if inside {
            enter(id)
        } else {
            leave(id)
        }
    }

    func clear() {
        cancelPendingExits()
        hoveredMessageID = nil
        isPointerInsideTranscript = false
    }

    func clearHover(for id: String) {
        guard hoveredMessageID == id else { return }
        cancelPendingExit(for: id)
        hoveredMessageID = nil
    }

    func setTranscriptHover(_ inside: Bool) {
        if inside {
            isPointerInsideTranscript = true
            cancelPendingExit(for: hoveredMessageID)
        } else {
            isPointerInsideTranscript = false
            scheduleExit(for: hoveredMessageID)
        }
    }

    private func enter(_ id: String) {
        cancelPendingExit(for: id)
        isPointerInsideTranscript = true
        if hoveredMessageID != id {
            hoveredMessageID = id
        }
    }

    private func leave(_ id: String) {
        guard hoveredMessageID == id else { return }
        scheduleExit(for: id)
    }

    private func scheduleExit(for id: String?) {
        guard let id else { return }
        cancelPendingExit(for: id)
        pendingExitIDs.insert(id)
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.pendingExitIDs.contains(id) else { return }
            self.pendingExitIDs.remove(id)
            self.exitWorkItems.removeValue(forKey: id)
            guard self.isPointerInsideTranscript == false else { return }
            self.hoveredMessageID = nil
        }
        exitWorkItems[id] = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: workItem)
    }

    private func cancelPendingExit(for id: String?) {
        guard let id else { return }
        exitWorkItems.removeValue(forKey: id)?.cancel()
        pendingExitIDs.remove(id)
    }

    private func cancelPendingExits() {
        exitWorkItems.values.forEach { $0.cancel() }
        exitWorkItems.removeAll()
        pendingExitIDs.removeAll()
    }
}

struct MessageBubble: View, Equatable {
    let message: MessageRecord
    /// Explicit selection identity from the parent. The message value can be
    /// reused/replaced by a store update while SwiftUI recycles the row, so
    /// equality must compare the identity used by the hover coordinator too.
    var selectionID: String = ""
    /// 由父视图显式传入：仅正在流式输出的最后一条为 true。
    /// 避免每个气泡都读 store.isSending/messages.last 导致全量重算。
    var isStreaming: Bool = false
    var searchQuery: String = ""
    var aggregatedThinking: String? = nil
    var suppressInlineReasoning: Bool = false
    var groupedTools: [Part]? = nil
    var suppressInlineTools: Bool = false
    /// A run's final user-facing answer owns the footer. Intermediate model
    /// steps only contribute thinking/tools to the anchor and must not draw
    /// their own "time · duration · token" row.
    var showFooter: Bool = true
    /// An assistant row whose prose/reasoning/tools were all merged into the
    /// run's anchor still needs to exist when it owns the run footer.
    var forceRenderForRunFooter: Bool = false
    var isLastMessage: Bool = false
    /// First assistant row of a run — draws the avatar + name header.
    var isTurnStart: Bool = false

    /// These were previously read straight off `@EnvironmentObject store` /
    /// `providers` inside the bubble body. That observed EVERY `@Published`
    /// change on those objects — including `store.draft` on each keystroke — so
    /// typing re-evaluated every visible bubble's body. Passing them in as
    /// plain props (the same way `isStreaming` already was) keeps a bubble's
    /// body dependent only on its own message and these scalars. Rollback /
    /// regenerate actions go up as closures instead of reaching into the store.
    var isSending: Bool = false
    /// Pre-resolved display name for the message's model (footer metadata).
    var resolvedModelName: String? = nil
    /// Store state the tool cards need, pre-resolved by the parent so cards
    /// do not observe `SessionStore` (see `ToolCardContext`).
    var toolCardContext: ToolCardContext = ToolCardContext()
    var onEdit: (() -> Void)? = nil
    var onRevert: (() -> Void)? = nil
    var onRegenerate: (() -> Void)? = nil

    /// Value equality for the bubble. SwiftUI uses this to skip re-rendering a
    /// row whose inputs did not change when the parent body re-evaluates (e.g.
    /// on every keystroke, since ChatView observes `store`). The action
    /// closures are deliberately excluded: they are re-created each parent body
    /// but never affect what the row draws. `@AppStorage` fontSize still drives
    /// its own invalidation independently of this comparison.
    static func == (lhs: MessageBubble, rhs: MessageBubble) -> Bool {
        lhs.message == rhs.message
            && lhs.selectionID == rhs.selectionID
            && lhs.isStreaming == rhs.isStreaming
            && lhs.searchQuery == rhs.searchQuery
            && lhs.aggregatedThinking == rhs.aggregatedThinking
            && lhs.suppressInlineReasoning == rhs.suppressInlineReasoning
            && lhs.groupedTools == rhs.groupedTools
            && lhs.suppressInlineTools == rhs.suppressInlineTools
            && lhs.showFooter == rhs.showFooter
            && lhs.forceRenderForRunFooter == rhs.forceRenderForRunFooter
            && lhs.isLastMessage == rhs.isLastMessage
            && lhs.isTurnStart == rhs.isTurnStart
            && lhs.isSending == rhs.isSending
            && lhs.resolvedModelName == rhs.resolvedModelName
            && lhs.toolCardContext == rhs.toolCardContext
            && lhs.showsActions == rhs.showsActions
            // fontSize is a stored prop (passed by the parent) so a change to
            // it is visible here and re-renders under `.equatable()`.
            && lhs.chatFontSize == rhs.chatFontSize
    }

    /// Chat body font size, passed by the parent from `AppSettings.chatFontSize`
    /// so it participates in value equality (a `@AppStorage` dynamic property
    /// would be invisible to `==` and skipped under `.equatable()`).
    var chatFontSize: Double = 14.0
    /// Parent-owned hover selection. Only one bubble receives true, so a
    /// delayed hover callback on another row cannot leave several strips open.
    var showsActions = false
    var onHoverChanged: ((Bool) -> Void)?
    var onRowDisappear: (() -> Void)?

    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?

    private var isStreamingThis: Bool { isStreaming }

    /// Shared effort label mapping used by the composer and message metadata.
    static func effortLabelShared(_ variant: String) -> String {
        switch variant.lowercased() {
        case "none": return NSLocalizedString("None", comment: "effort level")
        case "low": return NSLocalizedString("Low", comment: "effort level")
        case "medium": return NSLocalizedString("Medium", comment: "effort level")
        case "high": return NSLocalizedString("High", comment: "effort level")
        case "xhigh": return NSLocalizedString("Extra high", comment: "effort level")
        case "max": return NSLocalizedString("Max", comment: "effort level")
        case "default": return "default"
        default: return variant.prefix(1).uppercased() + variant.dropFirst()
        }
    }

    /// One attachment as a copyable line. A pasted image is carried as a
    /// multi-kilobyte `data:` URL; appending that to the clipboard turns
    /// "copy message" into a wall of base64, so inline payloads collapse to
    /// the filename (or a type placeholder) and only real file URLs survive.
    private func attachmentLine(_ part: Part) -> String {
        Self.attachmentLine(filename: part.filename, mime: part.mime, url: part.url)
    }

    /// Pure form so the copy/export contract can be tested without SwiftUI.
    static func attachmentLine(filename: String?, mime: String?, url: String?) -> String {
        let name = filename?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let link = url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if link.hasPrefix("data:") {
            if !name.isEmpty { return name }
            let isImage = mime?.hasPrefix("image/") == true
            return NSLocalizedString(
                isImage ? "Image" : "Attachment",
                comment: "attachment label"
            )
        }
        return [name, link].filter { !$0.isEmpty }.joined(separator: " — ")
    }

    /// Plain text content of the message, for copy / export actions.
    /// File parts are included so an attachment-only message has something
    /// to copy instead of silently clearing the pasteboard.
    private var messageText: String {
        message.parts.compactMap { part -> String? in
            guard !part.isInjected else { return nil }
            if part.type == "file" {
                let line = attachmentLine(part)
                return line.isEmpty ? nil : line
            }
            guard part.type == "text", let text = part.text else { return nil }
            let cleaned = visiblePartText(text, useMarkdown: !isUser)
            return cleaned.isEmpty ? nil : cleaned
        }
        .filter { !$0.isEmpty }
        .joined(separator: "\n\n")
    }

    /// Markdown-preserving copy: keeps fenced code and reasoning sections so
    /// pasting into another tool retains the answer's structure.
    private var messageMarkdown: String {
        message.parts.compactMap { part -> String? in
            guard !part.isInjected else { return nil }
            if part.type == "file" {
                let line = attachmentLine(part)
                return line.isEmpty ? nil : line
            }
            if part.type == "reasoning", let text = part.text, !text.isEmpty {
                return "<details><summary>\(NSLocalizedString("Thinking", comment: ""))</summary>\n\n\(text)\n\n</details>"
            }
            guard let text = part.text else { return nil }
            let cleaned = visiblePartText(text, useMarkdown: !isUser)
            return cleaned.isEmpty ? nil : cleaned
        }
        .filter { !$0.isEmpty }
        .joined(separator: "\n\n")
    }

    private var isUser: Bool { message.info.role == "user" }

    /// Whether this row has anything to draw. Bookkeeping-only messages
    /// (`compaction`, `debug-state`) and injected context are false, so they
    /// no longer render as an empty bubble with just a timestamp.
    private var hasRenderableContent: Bool {
        forceRenderForRunFooter || Self.shouldRender(
            in: message,
            aggregatedThinking: aggregatedThinking,
            groupedTools: groupedTools,
            suppressesInlineReasoning: suppressInlineReasoning,
            suppressesInlineTools: suppressInlineTools
        )
    }

    /// The bubble needs no footer of its own when all of its content is drawn
    /// by the run's anchor (aggregated thinking/tool cards). Intermediate
    /// steps keep their usage data; the run footer consumes it once.
    private var hasFooterContent: Bool {
        showFooter
    }

    /// Whether the transcript has anything to draw for this message.
    ///
    /// A lone `tool` part never forms a `ToolRunGroup` (groups need more than
    /// one call), so it must count as visible on its own. Without this a
    /// tool-only assistant message — `step-start`, `tool`, `step-finish` —
    /// disappeared entirely.
    static func shouldRender(
        in message: MessageRecord,
        aggregatedThinking: String? = nil,
        groupedTools: [Part]? = nil,
        suppressesInlineReasoning: Bool = false,
        suppressesInlineTools: Bool = false
    ) -> Bool {
        let isUser = message.info.role == "user"
        // User prompts are verbatim; only assistant output has model
        // bookkeeping lines that get filtered. Using markdown mode for a
        // prompt could hide a whole bubble ("searching for X (in src)").
        let hasText = message.parts.contains { part in
            guard part.type == "text", !part.isInjected else { return false }
            return !visiblePartText(part.text ?? "", useMarkdown: !isUser).isEmpty
        }
        // A member of a multi-call run has its tools drawn once by the
        // anchor's `ToolRunPanel`; counting the hidden copy here would bring
        // back a row containing only a timestamp.
        let hasInlineTool = !suppressesInlineTools && message.parts.contains {
            !$0.isInjected && $0.type == "tool"
        }
        // `step`/`subtask`/`task` are trace cards, but `step-start` and
        // `step-finish` are bookkeeping markers around a tool call. Treating
        // every `step*` part as visible left one footer-only row per tool
        // round, which showed up as repeated "time · duration · token" lines
        // and large vertical gaps below a grouped tool run.
        let hasTrace = message.parts.contains { part in
            !part.isInjected && ["step", "subtask", "task"].contains(part.type)
        }
        // A reasoning part in a grouped member is drawn once by the anchor's
        // ThinkingPanel. Counting the hidden copy here made those members
        // render as empty rows carrying only their own footer.
        let hasInlineReasoning = !suppressesInlineReasoning && message.parts.contains {
            !$0.isInjected && $0.type == "reasoning"
                && !($0.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return hasText
            || aggregatedThinking?.isEmpty == false
            || groupedTools?.isEmpty == false
            || hasInlineTool
            || hasTrace
            || hasInlineReasoning
            // A file part is visible even when the server omits `filename`
            // (some pasted images arrive without one). Requiring a name hid
            // the whole user message, chip included.
            || message.parts.contains { !$0.isInjected && $0.type == "file" }
    }

    private var usageCapsuleLabel: String? {
        // Footer-only updates carry usage in `info` but no visible part. They
        // previously rendered as a lone "time · duration · token" row below a
        // tool run. The real reply owns the same usage capsule, so suppress
        // this ghost row and let `shouldRender` keep the transcript clean.
        guard let tokens = message.info.tokens, hasRenderableContent else { return nil }
        // Codex's footer reports generated tokens, not the whole request
        // context. Counting cached context here made every reply show ~33k
        // tokens with an arrow and obscured the small generated count.
        let generated = (tokens.output ?? 0) + (tokens.reasoning ?? 0)
        guard generated > 0 else { return nil }
        return compactTokenCount(generated)
    }

    private var microSize: CGFloat {
        ChatTypography.micro(chatFontSize)
    }

    /// Persistent tail metadata. Token counts must not depend on hover (or on
    /// the server reporting a model id), otherwise a finished reply can look
    /// like it produced no usage at all.
    private var assistantFooterMetadata: String? {
        let info = message.info
        var pieces: [String] = []

        if let modelID = info.modelID {
            let modelName = resolvedModelName ?? modelID
            pieces.append(modelName)
        }

        if let tokens = info.tokens {
            let generated = (tokens.output ?? 0) + (tokens.reasoning ?? 0)
            if generated > 0 {
                pieces.append(String(format: NSLocalizedString("Generated %@", comment: "per-message generated tokens"), compactTokenCount(generated)))
            }
            if let input = tokens.input, input > 0 {
                pieces.append(String(format: NSLocalizedString("Input %@", comment: "per-message uncached tokens"), compactTokenCount(input)))
            }
            if let cached = tokens.cache?.read, cached > 0 {
                pieces.append(String(format: NSLocalizedString("Cached %@", comment: "per-message cache hits"), compactTokenCount(cached)))
            }
        }

        if let variant = info.variant {
            let label = Self.effortLabelShared(variant)
            if label != "default" {
                pieces.append(String(format: NSLocalizedString("Effort: %@", comment: ""), label))
            }
        }
        if let cost = info.cost, cost > 0 {
            pieces.append("$\(String(format: cost < 0.01 ? "%.4f" : "%.2f", cost))")
        }

        guard !pieces.isEmpty else { return nil }
        return pieces.joined(separator: " · ")
    }

    var body: some View {
        // Evaluate the (part-walking) renderability check once per body instead
        // of in `body`, `assistantMessage`, and the hover-row condition — each
        // call re-runs `shouldRender`, which scans every part through
        // `visiblePartText`. Passing it down keeps it to a single scan.
        let renderable = hasRenderableContent
        return Group {
            if renderable {
                if isUser {
                    userMessage
                } else {
                    assistantMessage(renderable: renderable)
                }
            }
        }
        .contextMenu {
            if isUser {
                Button(NSLocalizedString("Edit & resend…", comment: "")) {
                    onEdit?()
                }
                // `isStreamingThis` is false for user messages by construction
                // (typewriting only applies to the trailing assistant turn), so
                // it never disabled anything here. Both rollback actions race
                // the in-flight turn and must key off the session state.
                .disabled(isSending)
                Button(NSLocalizedString("Revert to here…", comment: "")) {
                    onRevert?()
                }
                .disabled(isSending)
            } else {
                if isLastMessage {
                    Button(NSLocalizedString("Regenerate", comment: "")) {
                        onRegenerate?()
                    }
                    .disabled(isSending)
                }
                Button(NSLocalizedString("Revert to here…", comment: "")) {
                    onRevert?()
                }
                .disabled(isSending)
            }
        }
        .onDisappear {
            onRowDisappear?()
            copyResetTask?.cancel()
            copyResetTask = nil
        }
        .overlay(alignment: .bottomLeading) {
            if renderable {
                hoverActionRowOverlay
                    .offset(y: 16)
            }
        }
    }

    /// Assistant identity mark: a small brand tile plus the product name,
    /// drawn once at the start of a run. Without it the assistant's prose had
    /// no visible author while the user's turns were bubble-wrapped, which
    /// read as an unlabelled wall of text.
    private var assistantIdentity: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Theme.brandPurple, Theme.brandPurple.opacity(0.72)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 22, height: 22)
                .overlay(
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                )
            Text(NSLocalizedString("DevEco Code", comment: "assistant identity name"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
        }
        .padding(.bottom, 6)
    }

    private var userMessage: some View {
        HStack(alignment: .top, spacing: 8) {
            Spacer(minLength: 80)
            VStack(alignment: .trailing, spacing: 2) {
                userBubble
                if let time = message.info.createdDate {
                    Text(messageTimeLabel(time))
                        .font(.system(size: microSize))
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                        .padding(.trailing, 4)
                }
            }
                .contentShape(Rectangle())
                .onHover { inside in
                    onHoverChanged?(inside)
                }
        }
    }

    private var userBubble: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Keep the bubble for an attachment-only message: the file chip
            // is the content, and hiding it would leave an empty row.
            ForEach(message.parts.filter { !$0.isInjected }) { part in
                PartView(
                    part: part,
                    useMarkdown: false,
                    isStreaming: isStreamingThis,
                    searchQuery: searchQuery,
                    context: toolCardContext
                )
            }
        }
        .font(.system(size: ChatTypography.body(chatFontSize)))
        .lineSpacing(ChatTypography.lineSpacing(chatFontSize))
        .foregroundStyle(Theme.userBubbleText)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Theme.userBubble, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Theme.userBubbleStroke)
        )
    }

    private func assistantMessage(renderable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if isTurnStart {
                assistantIdentity
            }
            VStack(alignment: .leading, spacing: 8) {
                if let aggregatedThinking, !aggregatedThinking.isEmpty {
                    ThinkingPanel(
                        text: aggregatedThinking,
                        panelID: "\(message.id)-thinking"
                    )
                }
                if let groupedTools, !groupedTools.isEmpty {
                    ToolRunPanel(
                        parts: groupedTools,
                        context: toolCardContext,
                        panelID: "\(message.id)-tools"
                    )
                }
                ForEach(message.parts.filter {
                    !(suppressInlineReasoning && $0.type == "reasoning")
                        && !(suppressInlineTools && $0.type == "tool")
                        && !$0.isInjected
                        && !($0.type == "reasoning"
                             && ($0.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }) { part in
                    PartView(
                        part: part,
                        useMarkdown: true,
                        isStreaming: isStreamingThis,
                        searchQuery: searchQuery,
                        context: toolCardContext
                    )
                }

                if hasFooterContent {
                    HStack(spacing: 6) {
                        if let time = message.info.createdDate {
                            Text(messageTimeLabel(time))
                                .font(.system(size: microSize))
                                .foregroundStyle(.tertiary)
                                .monospacedDigit()
                        }
                        if let elapsed = message.info.elapsedDuration {
                            Text(elapsed)
                                .font(.system(size: microSize))
                                .foregroundStyle(.tertiary)
                                .monospacedDigit()
                        }
                        // Only paint the generated-token capsule when this
                        // row actually has prose/reasoning/tools. A bare
                        // bookkeeping row should not look like a reply.
                        if renderable, let label = usageCapsuleLabel, let metadata = assistantFooterMetadata {
                            Text(label)
                                .font(.system(size: microSize, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Theme.chipFill, in: Capsule())
                                .help(metadata)
                                .accessibilityElement(children: .combine)
                                .accessibilityLabel(Text(label))
                                .accessibilityHint(Text(metadata))
                        }
                    }
                }
            }
            .font(.system(size: ChatTypography.body(chatFontSize)))
            .lineSpacing(ChatTypography.lineSpacing(chatFontSize))
            .padding(.vertical, 3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { inside in
            onHoverChanged?(inside)
        }
    }

    private var hoverActionRow: some View {
        ZStack(alignment: .topLeading) {
            hoverActionBar
                .opacity(showsActions ? 1 : 0)
                .allowsHitTesting(showsActions)
                .accessibilityHidden(!showsActions)
        }
        .frame(height: 0)
        .zIndex(10)
    }

    private var hoverActionRowOverlay: some View {
        hoverActionRow
            .frame(maxWidth: .infinity, minHeight: 0, alignment: .topLeading)
            .overlay(alignment: .topLeading) {
                hoverActionBridge
            }
    }

    /// Keeps hover continuous between the bubble and the strip without
    /// covering the assistant identity tile at the bubble's top-left.
    private var hoverActionBridge: some View {
        Color.clear
            .frame(width: 140, height: 16)
            .contentShape(Rectangle())
            .onHover { inside in
                onHoverChanged?(inside)
            }
    }

    /// Hover action strip: copy, edit & resend (user messages), revert.
    private var hoverActionBar: some View {
        HStack(spacing: 2) {
            if isUser {
                actionButton(
                    copied ? "checkmark" : "doc.on.doc",
                    help: NSLocalizedString("Copy message", comment: ""),
                    tint: copied ? Color.primary : Color.secondary
                ) {
                    copyMessage()
                }
            } else {
                if copied {
                    Label(NSLocalizedString("Copied", comment: ""), systemImage: "checkmark.circle.fill")
                        .font(.system(size: ChatTypography.micro(chatFontSize), weight: .medium))
                        .foregroundStyle(.green)
                } else {
                    Menu {
                        Button(NSLocalizedString("Copy answer", comment: "")) { copyMessage() }
                        Button(NSLocalizedString("Copy Markdown", comment: "")) { copyMessage(asMarkdown: true) }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "doc.on.doc")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(Color.secondary)
                        }
                        .padding(4)
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help(NSLocalizedString("Copy answer", comment: ""))
                    .accessibilityLabel(Text(NSLocalizedString("Copy answer", comment: "")))
                }
            }
            if message.info.role == "user" {
                actionButton("pencil", help: NSLocalizedString("Edit & resend…", comment: "")) {
                    onEdit?()
                }
                .disabled(isSending)
            } else if isLastMessage {
                actionButton("arrow.clockwise", help: NSLocalizedString("Regenerate", comment: "")) {
                    onRegenerate?()
                }
                .disabled(isSending)
            }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .background(Theme.chromeFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Theme.refinedSurfaceStroke))
        .padding(.horizontal, 6)
    }

    private func actionButton(_ systemImage: String, help: String, tint: Color = .secondary, action: @escaping () -> Void) -> some View {
        Button {
            action()
        } label: {
            Image(systemName: systemImage)
                .font(.caption)
                .foregroundStyle(tint)
                .padding(4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(Text(help))
    }

    private func copyMessage() {
        copyMessage(asMarkdown: false)
    }

    private func copyMessage(asMarkdown: Bool) {
        let text = asMarkdown ? messageMarkdown : messageText
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            copied = false
        }
    }

}

struct TodoPanel: View {
    let todos: [TodoItem]
    @State private var expanded = true

    private var doneCount: Int { todos.filter(\.isDone).count }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(todos) { todo in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        statusIcon(todo)
                            .font(.system(size: 13))
                        Text(todo.content)
                            .font(.system(size: 14))
                            .strikethrough(todo.isDone || todo.isCancelled)
                            .foregroundStyle(todo.isDone || todo.isCancelled ? .secondary : .primary)
                    }
                }
            }
            .padding(.leading, 8)
            .padding(.vertical, 4)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "checklist")
                Text(NSLocalizedString("Todos", comment: ""))
                    .font(.system(size: 14, weight: .semibold))
                Text("\(doneCount)/\(todos.count)")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Theme.chromeFill)
    }

    @ViewBuilder
    private func statusIcon(_ todo: TodoItem) -> some View {
        if todo.isDone {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        } else if todo.isCancelled {
            Image(systemName: "xmark.circle").foregroundStyle(.secondary)
        } else if todo.isInProgress {
            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.blue)
        } else {
            Image(systemName: "circle").foregroundStyle(.secondary)
        }
    }
}

/// Reveals assistant text at a comfortable reading speed even when the
/// server delivers the whole reply in one burst. Follows live deltas closely
/// when they arrive gradually; when `isStreaming` flips false after a burst,
/// it keeps draining the remaining backlog instead of snapping to the end.
private struct StreamingTextView: View {
    let target: String
    let useMarkdown: Bool
    var isStreaming: Bool = false
    let searchQuery: String

    @AppStorage(AppSettings.Keys.chatFontSize)
    private var chatFontSize = 14.0
    @StateObject private var reveal = StreamingReveal()

    /// True while the server is actually appending to the transcript. The
    /// `isStreaming` flag alone flips false the moment the network run ends,
    /// which made cached large replies snap to their final glyph instead of
    /// finishing the typewriter pass.
    private var revealIsStreaming: Bool {
        isStreaming || (reveal.activated && !reveal.finished)
    }

    /// Historical messages (never streaming) render the full text instantly.
    /// Only bubbles that actually went through a live run use the typewriter.
    private var isTypewriterActive: Bool {
        reveal.activated && !reveal.finished
    }

    private var shown: String {
        if !reveal.activated {
            return target
        }
        return reveal.text
    }

    /// A bubble is live only while the server is appending or the typewriter
    /// is still catching up. A live reply renders as one plain-text block so
    /// it never appears twice or changes block spacing mid-stream; the full
    /// Markdown renderer takes over once the run ends.
    private var isLive: Bool {
        isStreaming || isTypewriterActive
    }

    private var plainContent: String {
        guard isLive, !shown.isEmpty, !shown.hasSuffix("\n") else { return shown }
        return shown + "▍"
    }

    var body: some View {
        Group {
            if useMarkdown {
                // A live reply is one plain-text block. Rendering a Markdown
                // prefix beside a plain tail made the same answer appear in
                // two places and changed block spacing whenever the boundary
                // crossed a newline (the "text jumps" the user reported).
                // The full Markdown renderer takes over once the run ends.
                if isLive {
                    // Live frames re-enter this body every ~24ms with a longer
                    // and longer `plainContent`. Running `NSDataDetector` over
                    // the whole accumulated text each tick is O(n²) and was the
                    // main cause of long-reply stutter. Link detection is pure
                    // presentation, so defer it to the final Markdown pass and
                    // render live text as a cheap `Text` (search highlight only
                    // when ⌘F is active). Links appear the moment the run ends.
                    livePlainText(plainContent)
                } else {
                    MarkdownContentView(content: shown, searchQuery: searchQuery)
                }
            } else if !searchQuery.isEmpty,
                      let attributed = highlightedAttributedString(plainContent, query: searchQuery) {
                Text(attributed)
                    .tracking(ChatTypography.tracking)
                    .font(.system(size: ChatTypography.body(chatFontSize)))
                    .lineSpacing(ChatTypography.lineSpacing(chatFontSize))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 44, alignment: .topLeading)
            } else {
                linkText(plainContent, searchQuery: searchQuery)
            }
        }
        .onAppear { reveal.update(target: target, isStreaming: revealIsStreaming) }
        .onChange(of: target) { newTarget in reveal.update(target: newTarget, isStreaming: revealIsStreaming) }
        .onChange(of: revealIsStreaming) { newValue in reveal.update(target: target, isStreaming: newValue) }
    }

    /// Live-render a streaming reply without link detection. During ⌘F we still
    /// highlight the query (a single pass, no `NSDataDetector`); otherwise it is
    /// a plain `Text`, which is what the typewriter needs each tick.
    @ViewBuilder
    private func livePlainText(_ text: String) -> some View {
        if !searchQuery.isEmpty,
           let attributed = highlightedAttributedString(text, query: searchQuery) {
            Text(attributed)
                .tracking(ChatTypography.tracking)
                .font(.system(size: ChatTypography.body(chatFontSize)))
                .lineSpacing(ChatTypography.lineSpacing(chatFontSize))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 44, alignment: .topLeading)
        } else {
            Text(text)
                .tracking(ChatTypography.tracking)
                .font(.system(size: ChatTypography.body(chatFontSize)))
                .lineSpacing(ChatTypography.lineSpacing(chatFontSize))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// One timer per streaming bubble, on the main run loop, publishing at most
/// every 24ms. Grapheme clusters are honored so Chinese and emoji are never
/// cut in half.
@MainActor
final class StreamingReveal: ObservableObject {
    @Published private(set) var text = ""

    /// Grapheme cluster buffer for the current target. A stream normally
    /// appends, so this grows incrementally instead of rebuilding a prefix
    /// string on every 24ms tick.
    private var characters: [Character] = []
    private var displayedCount = 0
    private var lastTick = Date.distantPast
    /// The last target the array was synced with. Streaming appends, so the
    /// next target almost always has this as a (byte-verified) prefix — the
    /// fast path then appends only the new tail instead of re-segmenting the
    /// whole answer every delta (which made long replies O(n²) on the main
    /// thread).
    private var lastTarget: String?
    /// At most one queued tick. Without this, a burst of `update` calls could
    /// start several independent asyncAfter chains that all mutate `text`.
    private var tickScheduled = false
    /// Set only when the bubble has actually been in a live streaming state.
    private(set) var activated = false
    var finished: Bool { displayedCount >= characters.count }

    /// ~62 glyphs/second: fast enough for short answers, slow enough that a
    /// one-shot 300-glyph burst visibly types over a few seconds.
    private static let glyphsPerSecond = 62.0
    private static let minInterval = 0.024
    private static let seedGlyphCount = 6

    func update(target newTarget: String, isStreaming newStreaming: Bool) {
        let signpost = Performance.signposter.beginInterval(
            "StreamingReveal.update",
            "targetChars=\(newTarget.count) streaming=\(newStreaming)"
        )
        defer { Performance.signposter.endInterval("StreamingReveal.update", signpost) }
        if newStreaming {
            if !activated {
                activated = true
                lastTick = Date()
            }
        }
        if let last = lastTarget, newTarget.hasPrefix(last) {
            // Fast path (every streaming delta): `hasPrefix` compares UTF-8
            // bytes, and the invariant `characters == Array(last)` means the
            // suffix slice starts on a grapheme boundary. No re-segmentation
            // of the already-revealed text.
            if newTarget.endIndex != last.endIndex {
                characters.append(contentsOf: newTarget[last.endIndex...])
            }
        } else {
            // Rare path: shrink or rewrite — O(n) grapheme work is fine here.
            let oldCount = characters.count
            if newTarget.count < oldCount {
                // A reverted tail clamps in place. Rebuilding on a shrink is rare;
                // it must not replay the whole answer from the seed glyphs.
                characters = Array(newTarget)
                displayedCount = characters.count
                text = newTarget
            } else if !newTarget.elementsEqual(characters) {
                let common = zip(text, newTarget).prefix { $0 == $1 }.count
                characters = Array(newTarget)
                displayedCount = min(common, characters.count)
                text = String(characters.prefix(displayedCount))
            }
        }
        lastTarget = newTarget
        guard activated else { return }
        if newStreaming && displayedCount == 0 && !characters.isEmpty {
            advance(min(Self.seedGlyphCount, characters.count))
        }
        if !newStreaming && displayedCount == 0 {
            displayedCount = characters.count
            text = newTarget
            return
        }
        ensureTicking()
    }

    private func ensureTicking() {
        guard displayedCount < characters.count else {
            // Caught up with the transcript. `text` is only ever written by
            // `advance` and the rebuild branches above, and caught-up implies
            // nothing was appended in this update — so it already matches and
            // the old full `String(characters)` rebuild was pure waste.
            return
        }
        let now = Date()
        let elapsed = now.timeIntervalSince(lastTick)
        guard elapsed >= Self.minInterval else {
            // Arriving early (e.g. right after activation) must still leave a
            // timer behind; otherwise a short reply freezes mid-sentence when
            // the stream ends before the next update arrives.
            scheduleTick(after: Self.minInterval - elapsed)
            return
        }
        let step = max(1, min(3, Int(Self.glyphsPerSecond * elapsed)))
        lastTick = now
        advance(step)
        if displayedCount < characters.count {
            scheduleTick(after: Self.minInterval)
        }
    }

    private func advance(_ step: Int) {
        let next = min(step, characters.count - displayedCount)
        guard next > 0 else { return }
        let wasEmpty = displayedCount == 0
        let end = displayedCount + next
        text.append(contentsOf: characters[displayedCount..<end])
        displayedCount = end
        if wasEmpty {
            Performance.signposter.emitEvent("StreamingReveal.firstText")
        }
    }

    private func scheduleTick(after delay: TimeInterval) {
        guard !tickScheduled else { return }
        tickScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay)) { [weak self] in
            guard let self else { return }
            self.tickScheduled = false
            self.ensureTicking()
        }
    }
}

private struct PartView: View {
    let part: Part
    let useMarkdown: Bool
    var isStreaming: Bool = false
    /// When set (⌘F search active), plain-text parts highlight the matches.
    var searchQuery: String = ""
    /// Store state for tool cards, pre-resolved by the parent.
    var context: ToolCardContext = ToolCardContext()

    @AppStorage(AppSettings.Keys.chatFontSize)
    private var chatFontSize = 14.0

    var body: some View {
        switch part.type {
        case "text":
            let text = part.text ?? ""
            let visibleText = visiblePartText(text, useMarkdown: useMarkdown)
            if visibleText.isEmpty {
                EmptyView()
            } else {
                StreamingTextView(
                    target: visibleText,
                    useMarkdown: useMarkdown,
                    isStreaming: isStreaming,
                    searchQuery: searchQuery
                )
            }
        case "reasoning":
            ThinkingPanel(
                text: part.text ?? "",
                panelID: "part-\(part.id)-thinking"
            )
        case "tool":
            ToolCardView(part: part, context: context)
        case "step", "subtask", "task":
            TaskTraceCard(part: part)
        case "file":
            AttachmentChip(
                filename: part.filename ?? "",
                mime: part.mime,
                urlString: part.url
            )
        case "step-start", "step-finish", "snapshot", "patch",
             "compaction", "debug-state":
            // Server bookkeeping. `compaction` is drawn as a timeline divider
            // by ChatView; neither has user- or model-authored text, so the
            // default branch must not print the raw type name.
            EmptyView()
        default:
            // Never print the raw part type: `type` is a protocol field, not
            // something either side wrote. Unknown parts with no text carry
            // nothing to show.
            if let text = part.text?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                Text(text)
                    .font(.system(size: ChatTypography.meta(chatFontSize)))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct ThinkingPanel: View {
    let text: String
    let panelID: String

    @AppStorage(AppSettings.Keys.chatFontSize)
    private var chatFontSize = 14.0
    @EnvironmentObject private var detailCoordinator: TranscriptDetailCoordinator
    @State private var expanded: Bool

    init(text: String, panelID: String) {
        self.text = text
        self.panelID = panelID
        _expanded = State(initialValue: AppSettings.expandThinking)
    }

    private var isFloatingOpen: Bool {
        detailCoordinator.isPresenting(panelID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: expanded ? 6 : 0) {
            // A plain disclosure row instead of `DisclosureGroup`: the system
            // control draws its own chevron, indent and padding, which made
            // the reasoning row sit visually apart from the tool row above it.
            Button {
                if AppSettings.expandThinking {
                    withAnimation(.snappy(duration: 0.22, extraBounce: 0.04)) { expanded.toggle() }
                } else {
                    detailCoordinator.toggle(
                        TranscriptDetailCoordinator.Presentation(
                            id: panelID,
                            title: NSLocalizedString("Thinking", comment: ""),
                            thinkingText: text,
                            toolParts: [],
                            toolContext: ToolCardContext()
                        )
                    )
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "brain")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.tertiary)
                    Text(NSLocalizedString("Thinking", comment: ""))
                        .font(.system(size: ChatTypography.micro(chatFontSize), weight: .medium))
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.quaternary)
                        .rotationEffect(.degrees((expanded || isFloatingOpen) ? 90 : 0))
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                Text(text)
                    .font(.system(size: ChatTypography.meta(chatFontSize)))
                    .lineSpacing(ChatTypography.lineSpacing(chatFontSize))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.leading, 17)
                    .padding(.bottom, 2)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .onChange(of: text) { newText in
            guard isFloatingOpen else { return }
            detailCoordinator.updateThinking(id: panelID, text: newText)
        }
    }
}

private struct ToolRunPanel: View {
    let parts: [Part]
    var context: ToolCardContext = ToolCardContext()
    let panelID: String

    @AppStorage(AppSettings.Keys.chatFontSize)
    private var chatFontSize = 14.0
    @EnvironmentObject private var detailCoordinator: TranscriptDetailCoordinator

    private var isRunning: Bool {
        parts.contains { $0.state?.status == "running" }
    }

    private var isOpen: Bool {
        detailCoordinator.isPresenting(panelID)
    }

    private func summary(for parts: [Part]) -> String {
        String(
            format: NSLocalizedString("Execution · %d steps", comment: ""),
            parts.count
        )
    }

    private var summary: String {
        summary(for: parts)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                detailCoordinator.toggle(
                    TranscriptDetailCoordinator.Presentation(
                        id: panelID,
                        title: summary,
                        thinkingText: nil,
                        toolParts: parts,
                        toolContext: context
                    )
                )
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isRunning ? "gearshape.2" : "terminal")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.tertiary)
                    Text(summary)
                        .font(.system(size: ChatTypography.micro(chatFontSize), weight: .medium))
                        .foregroundStyle(.secondary)
                    if isRunning {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.quaternary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                    Spacer(minLength: 0)
                }
                // No card background: a filled row competed with the answer
                // itself. The transcript reads as one column with quiet,
                // clickable affordances in between.
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .onChange(of: parts) { newParts in
            guard isOpen else { return }
            detailCoordinator.updateTools(
                id: panelID,
                title: summary(for: newParts),
                parts: newParts,
                context: context
            )
        }
        .onChange(of: context) { newContext in
            guard isOpen else { return }
            detailCoordinator.updateTools(
                id: panelID,
                title: summary,
                parts: parts,
                context: newContext
            )
        }
    }
}

import SwiftUI
import AppKit

struct ChatView: View {
    @Binding var showSearch: Bool
    @Binding var section: AppSection
    let openWorkPanelTab: (WorkPanelTab) -> Void
    var windowNumber: Int? = nil

    @EnvironmentObject var store: SessionStore
    @EnvironmentObject var providers: ProviderStore
    @EnvironmentObject var server: ServerManager
    @EnvironmentObject var tooling: ToolingStore

    /// Codex renders chat at roughly 42–46rem. The composer and transcript
    /// share one column; 736px keeps paragraphs readable while matching the
    /// centered input width used by the desktop client.
    private let contentMaxWidth: CGFloat = 760
    /// Stable scroll target for the inline failure card at the transcript tail.
    private static let inlineErrorAnchor = "inline-error-anchor"

    @AppStorage(AppSettings.Keys.autoScroll)
    private var autoScroll = true
    @AppStorage(AppSettings.Keys.sendOnEnter)
    private var sendOnEnter = true
    @AppStorage(AppSettings.Keys.chatFontSize)
    private var chatFontSize = 14.0

    /// False once the user scrolls away from the tail; pauses stream follow
    /// and reveals the "Back to latest" pill.
    @State private var isNearBottom = true
    /// Incremental transcript-row derivation, so a streaming delta does not
    /// re-fold the whole conversation on every body evaluation.
    @State private var transcriptRows = TranscriptRowCache()
    /// True when the transcript is shorter than the viewport. Auto-scroll is
    /// pointless then, and `scrollTo(anchor: .bottom)` overscrolls such short
    /// transcripts so the first message gets clipped under the top row.
    @State private var transcriptFitsViewport = false
    /// Scroll position as a fraction of the scrollable content height.
    @State private var transcriptScrollProgress: CGFloat = 0
    @State private var isOverviewHovered = false
    @State private var isOverviewDragging = false

    /// The most recent tool part still running, for the sticky activity bar.
    /// (Kept as a standalone helper the activity bar subview calls; ChatView's
    /// own body no longer scans the whole transcript every frame.)

    @State private var historyIndex: Int?
    @State private var draftBeforeHistory = ""
    /// Mention/slash popup state lives in its own object so the debounced file
    /// lookup and index resets do not rebuild the transcript.
    /// `@State`, not `@StateObject`: the palette view observes this object,
    /// while ChatView only needs a stable reference for key handling. Using
    /// @StateObject here made every palette publish invalidate ChatView.
    @State private var paletteModel = ComposerPaletteModel()
    @State private var focusTrigger = 0
    @State private var searchQuery = ""
    @State private var searchMatchIndex = 0
    @StateObject private var messageActions = MessageActionsCoordinator()
    @State private var searchJumpTick = 0
    /// Measured height of the queued-prompt strip (0 when it is hidden).
    @State private var queuedStripHeight: CGFloat = 0
    @FocusState private var searchFocused: Bool
    @StateObject private var transcriptDetail = TranscriptDetailCoordinator()
    @State private var dragHover = false
    @State private var showModelPicker = false
    @State private var modelQuery = ""
    /// Emits the launch-to-composer marker exactly once per process so a GUI
    /// baseline can measure from `App.started` without counting session
    /// switches or window recreations.
    @State private var didAnnounceComposerReady = false

    private func applyCompletion(_ command: DevCommand) {
        let oldDraft = store.draft
        store.draft = command.mentionText
        if store.draft != oldDraft { store.bumpDraftToken() }
        focusTrigger += 1
    }

    private func insertSkill(_ command: DevCommand) {
        let insertion = command.mentionText
        AppSettings.rememberRecentSkill(command.name)
        let oldDraft = store.draft
        let trimmed = oldDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            store.draft = insertion
        } else {
            store.draft = oldDraft + (oldDraft.hasSuffix(" ") ? "" : " ") + insertion
        }
        if store.draft != oldDraft { store.bumpDraftToken() }
        focusTrigger += 1
    }

    /// The trailing "@query" token of the draft, if any — drives the file
    /// mention popup.
    private var mentionToken: String? {
        Self.mentionToken(in: store.draft)
    }

    /// Splits on whitespace AND newlines so @-mentions work after
    /// Shift+Enter line breaks too.
    static func mentionToken(in draft: String) -> String? {
        let last = draft
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .last.map(String.init) ?? ""
        guard last.hasPrefix("@"), last.count >= 1 else { return nil }
        return String(last.dropFirst())
    }

    private func attachMention(_ entry: FsEntry) {
        if let token = mentionToken, let range = store.draft.range(of: "@" + token, options: .backwards) {
            store.draft.removeSubrange(range)
            store.bumpDraftToken()
        }
        paletteModel.reset()
        // `fs/find` can report either a project-relative or an absolute path;
        // `appendingPathComponent` would nest an absolute one under the
        // project folder and attach a file that does not exist.
        let fileURL = resolveProjectPath(entry.path, projectDirectory: server.projectDirectory)
        // Apply the same project-directory invariant as pasted/dropped files:
        // fs/find can report an absolute path outside the workspace.
        addPastedFiles([fileURL])
        focusTrigger += 1
    }

    private func handlePaletteUp() -> Bool {
        let mentions = paletteModel.mentionMatches(draft: store.draft)
        if !mentions.isEmpty {
            paletteModel.mentionIndex = (paletteModel.mentionIndex - 1 + mentions.count) % mentions.count
            return true
        }
        guard !commandMatches.isEmpty else { return false }
        paletteModel.paletteIndex = (paletteModel.paletteIndex - 1 + commandMatches.count) % commandMatches.count
        return true
    }

    private func handlePaletteDown() -> Bool {
        let mentions = paletteModel.mentionMatches(draft: store.draft)
        if !mentions.isEmpty {
            paletteModel.mentionIndex = (paletteModel.mentionIndex + 1) % mentions.count
            return true
        }
        guard !commandMatches.isEmpty else { return false }
        paletteModel.paletteIndex = (paletteModel.paletteIndex + 1) % commandMatches.count
        return true
    }

    private func handlePaletteTab() -> Bool {
        let mentions = paletteModel.mentionMatches(draft: store.draft)
        if !mentions.isEmpty {
            let index = min(paletteModel.mentionIndex, mentions.count - 1)
            attachMention(mentions[index])
            return true
        }
        guard let token = commandPaletteToken,
              store.draft.hasSuffix(token), !commandMatches.isEmpty else { return false }
        let index = min(paletteModel.paletteIndex, commandMatches.count - 1)
        applyCompletion(commandMatches[index])
        return true
    }

    /// Enter with a palette visible completes the highlighted candidate
    /// instead of sending. "@" always completes; "/" and "$" only complete
    /// while the token is still being typed, so arguments still send normally.
    private func handlePaletteReturn() -> Bool {
        let mentions = paletteModel.mentionMatches(draft: store.draft)
        if !mentions.isEmpty {
            let index = min(paletteModel.mentionIndex, mentions.count - 1)
            attachMention(mentions[index])
            return true
        }
        if let token = commandPaletteToken,
           store.draft.hasSuffix(token), !commandMatches.isEmpty {
            let index = min(paletteModel.paletteIndex, commandMatches.count - 1)
            applyCompletion(commandMatches[index])
            return true
        }
        return false
    }

    /// Escape unwinds overlays first (candidate popup), then aborts a run.
    private func handleEscape() {
        if showSearch {
            closeSearch()
            return
        }
        if showModelPicker {
            showModelPicker = false
            return
        }
        if !paletteModel.mentionMatches(draft: store.draft).isEmpty {
            // Drop the trailing "@query" token so the popup stays closed.
            if let token = mentionToken,
               let range = store.draft.range(of: "@" + token, options: .backwards) {
                store.draft.removeSubrange(range)
                store.bumpDraftToken()
            }
            paletteModel.reset()
            return
        }
        if store.isSending {
            store.abort()
        }
    }

    private func addPastedFiles(_ urls: [URL]) {
        // Compare on a path-component boundary: a plain `hasPrefix` treats
        // "/work/proj-secret/x" as inside "/work/proj" and lets files outside
        // the workspace through.
        let root = server.projectDirectory.standardizedFileURL.path
        let rootPrefix = root.hasSuffix("/") ? root : root + "/"
        var rejected = 0
        for url in urls {
            let path = url.standardizedFileURL.path
            if path == root || path.hasPrefix(rootPrefix) {
                store.addFileAttachment(url: url)
            } else {
                // Keep going: a multi-select where one file lives outside the
                // project used to `return` on the first offender and silently
                // drop every valid file after it. Attach what we can, then
                // report the rejection once.
                rejected += 1
            }
        }
        if rejected > 0 {
            store.errorMessage = String(
                format: NSLocalizedString("Attachment must be inside the project directory: %@", comment: ""),
                server.projectDirectory.path
            )
        }
    }

    /// Composer "+" menu, mirroring Codex's attachment entry point. Files are
    /// limited to the project directory because the server can only read paths
    /// inside the workspace it was started for.
    private func chooseAttachments() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.directoryURL = server.projectDirectory
        panel.prompt = NSLocalizedString("Attach", comment: "composer attach button")
        guard panel.runModal() == .OK else { return }
        addPastedFiles(panel.urls)
        focusTrigger += 1
    }

    private func historyUp() {
        let history = AppSettings.promptHistory
        guard !history.isEmpty else { return }
        let oldDraft = store.draft
        if historyIndex == nil {
            draftBeforeHistory = store.draft
            historyIndex = 0
        } else if let current = historyIndex, current + 1 < history.count {
            historyIndex = current + 1
        }
        let index = historyIndex ?? 0
        store.draft = history[history.count - 1 - index]
        if store.draft != oldDraft { store.bumpDraftToken() }
    }

    /// Pure index math for Option+↓ recall. `nil` means "return to the saved
    /// draft" (no history, or stepped back past the newest entry). Clamping
    /// keeps a stale `current` safe if history was cleared/truncated in
    /// another window while this composer was mid-recall.
    nonisolated static func historyDownIndex(current: Int, historyCount: Int) -> Int? {
        guard historyCount > 0, current > 0 else { return nil }
        let steps = min(current - 1, historyCount - 1)
        return historyCount - 1 - steps
    }

    private func historyDown() {
        let history = AppSettings.promptHistory
        guard let current = historyIndex else { return }
        let oldDraft = store.draft
        guard let index = Self.historyDownIndex(current: current, historyCount: history.count) else {
            historyIndex = nil
            store.draft = draftBeforeHistory
            if store.draft != oldDraft { store.bumpDraftToken() }
            return
        }
        historyIndex = current - 1
        store.draft = history[index]
        if store.draft != oldDraft { store.bumpDraftToken() }
    }
    private var commandPaletteToken: String? {
        Self.commandPaletteToken(in: store.draft)
    }

    static func commandPaletteToken(in draft: String) -> String? {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let marker = trimmed.lastIndex(where: { $0 == "/" || $0 == "$" }) else { return nil }
        let token = String(trimmed[marker...])
        guard token.count <= 40 else { return nil }
        return token
    }

    private var commandMatches: [DevCommand] {
        guard let token = commandPaletteToken, !store.commands.isEmpty else { return [] }
        let marker = token.first == "$" ? "$" : "/"
        let typed = token.dropFirst().lowercased()
        if typed.isEmpty {
            return Array(store.commands.filter { marker == "$" ? $0.isSkill : !$0.isSkill }.prefix(8))
        }
        return Array(store.commands.filter { command in
            let matchesMarker = marker == "$" ? command.isSkill : !command.isSkill
            return matchesMarker && command.name.lowercased().contains(typed)
        }.prefix(8))
    }

    var body: some View {
        let signpost = Performance.signposter.beginInterval("ChatView.body")
        defer { Performance.signposter.endInterval("ChatView.body", signpost) }
        return VStack(spacing: 0) {
            chatTopBar
            if store.selectedSessionID == nil {
                emptyState
            } else {
                sessionArea
            }
        }
        .background(Theme.canvas)
        .environmentObject(transcriptDetail)
        // The split view re-applies the window's top inset per pane; opt out
        // so this row shares the titlebar row instead of sitting 28pt lower.
        .ignoresSafeArea(.container, edges: .top)
        // Codex floats a compact find field over the transcript's top-right
        // corner instead of inserting a full-width strip that squeezes it.
        .overlay(alignment: .topTrailing) {
            if showSearch, store.selectedSessionID != nil {
                searchOverlay
                    .padding(.top, 12)
                    .padding(.trailing, 16)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.easeOut(duration: 0.15), value: showSearch)
        .onAppear {
            MarkdownCache.configure()
            ImageCache.configure()
        }
    }

    /// The transcript's own top row. Codex keeps this seamless with the
    /// canvas: the project path on the left, transcript actions on the right.
    private var chatTopBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            Text(server.projectDirectory.path)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let branch = store.vcsBranch, !branch.isEmpty {
                Text(branch)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Theme.chipFill)
                    .clipShape(Capsule())
            }
            Spacer(minLength: 8)
            if store.selectedSessionID != nil {
                TranscriptToolbarActions(openWorkPanelTab: openWorkPanelTab)
            }
            AppChromeControls()
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
    }

    /// Full-area empty state: opaque so the input underneath is clearly not
    /// interactive, with an explicit call to action.
    private var emptyState: some View {
        VStack(spacing: 14) {
            if store.needsConsent {
                ConsentCard(
                    agreement: store.productAgreement,
                    isAccepting: store.isAcceptingConsent,
                    onAccept: {
                        Task { await store.acceptConsent() }
                    }
                )
                .padding(.horizontal, 24)
            } else {
                Image(systemName: "bubble.left.and.bubble.right")
                    .font(.system(size: 40))
                    .foregroundStyle(.secondary)
                Text(NSLocalizedString("Select a session or create a new one", comment: ""))
                    .foregroundStyle(.secondary)
                if server.state == .running {
                    Button {
                        store.createSession()
                    } label: {
                        Label(NSLocalizedString("New Session", comment: ""), systemImage: "plus.circle.fill")
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    HStack(spacing: 6) {
                        if server.state == .starting {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(serverStatusLabel)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if server.state == .stopped || server.state == .failed {
                        Button(NSLocalizedString("Start Server", comment: "")) { server.start() }
                            .controlSize(.small)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.canvas)
    }

    private var serverStatusLabel: String {
        switch server.state {
        case .running: return NSLocalizedString("Connected", comment: "")
        case .starting: return NSLocalizedString("Starting…", comment: "")
        case .failed: return NSLocalizedString("Failed", comment: "")
        case .stopped: return NSLocalizedString("Stopped", comment: "")
        }
    }

    private var projectName: String {
        let name = server.projectDirectory.lastPathComponent
        return name.isEmpty ? server.projectDirectory.path : name
    }

    /// Compact floating find field, anchored to the transcript's top-right.
    private var searchOverlay: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)

            TextField(NSLocalizedString("Search in conversation", comment: ""), text: $searchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($searchFocused)
                .onSubmit {
                    // Enter = next match, Shift+Enter = previous.
                    let backwards = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
                    jumpSearch(backwards ? -1 : 1)
                }

            if !searchQuery.isEmpty {
                Text(searchMatchIndex < visibleMessages.count
                     ? "\(searchMatchIndex + 1)/\(visibleMessages.count)"
                     : "0/0")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .fixedSize()
            }

            Button { jumpSearch(-1) } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(visibleMessages.isEmpty)
            .help(NSLocalizedString("Previous match", comment: ""))
            .accessibilityLabel(Text(NSLocalizedString("Previous match", comment: "")))

            Button { jumpSearch(1) } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(visibleMessages.isEmpty)
            .help(NSLocalizedString("Next match", comment: ""))
            .accessibilityLabel(Text(NSLocalizedString("Next match", comment: "")))

            Button {
                closeSearch()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(NSLocalizedString("Close search", comment: ""))
            .accessibilityLabel(Text(NSLocalizedString("Close search", comment: "")))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(width: 336)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(Theme.softStroke)
        )
        .shadow(color: .black.opacity(0.16), radius: 10, y: 3)
        .onExitCommand { closeSearch() }
        .onAppear {
            DispatchQueue.main.async { searchFocused = true }
        }
    }

    private func closeSearch() {
        showSearch = false
        searchQuery = ""
        searchMatchIndex = 0
        searchFocused = false
    }

    private func useStarterPrompt(_ prompt: String) {
        let oldDraft = store.draft
        store.draft = prompt
        if store.draft != oldDraft { store.bumpDraftToken() }
        focusTrigger += 1
    }

    /// A purposeful first-run surface instead of an empty transcript.
    private var newConversationState: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "sparkles")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 42, height: 42)
                    .background(Color.accentColor.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 11))

                VStack(alignment: .leading, spacing: 5) {
                    Text(NSLocalizedString("Start a conversation", comment: ""))
                        .font(.title3.weight(.semibold))
                    Text(String(
                        format: NSLocalizedString("Ask DevEco to explore, change, or test %@.", comment: ""),
                        projectName
                    ))
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                Text(NSLocalizedString("Current project", comment: ""))
                    .font(.system(size: 14, weight: .medium))
                Text(server.projectDirectory.path)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.subtleFill)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(spacing: 8) {
                StarterPromptButton(
                    systemImage: "map",
                    title: NSLocalizedString("Explore this project", comment: ""),
                    detail: NSLocalizedString("Explain the architecture, entry points, and how to run it.", comment: "")
                ) {
                    useStarterPrompt(NSLocalizedString(
                        "Explore this project and explain its architecture, main entry points, and how to run and test it.",
                        comment: ""
                    ))
                }
                StarterPromptButton(
                    systemImage: "ladybug",
                    title: NSLocalizedString("Find and fix a bug", comment: ""),
                    detail: NSLocalizedString("Review the highest-impact issue, fix the root cause, and verify it.", comment: "")
                ) {
                    useStarterPrompt(NSLocalizedString(
                        "Review this project for the highest-impact bug. Explain the root cause, fix it, and run the relevant tests.",
                        comment: ""
                    ))
                }
                StarterPromptButton(
                    systemImage: "checkmark.seal",
                    title: NSLocalizedString("Run and fix tests", comment: ""),
                    detail: NSLocalizedString("Run the test suite, diagnose failures, and fix them.", comment: "")
                ) {
                    useStarterPrompt(NSLocalizedString(
                        "Run this project's test suite, diagnose any failures, fix them, and rerun the tests.",
                        comment: ""
                    ))
                }
            }
        }
        .frame(maxWidth: contentMaxWidth, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.top, 64)
    }

    /// The selected row is a local placeholder: the server's latest session
    /// list does not contain it. Showing the starter prompts here would imply
    /// the conversation is empty and invite a prompt that cannot be sent.
    private var unavailableConversationState: some View {
        VStack(spacing: 10) {
            Image(systemName: "questionmark.folder")
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(.secondary)
            Text(NSLocalizedString("This conversation is no longer available on the server.", comment: ""))
                .font(.system(size: 15, weight: .semibold))
            Text(NSLocalizedString("Your draft was kept. Start a new session to send it.", comment: ""))
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
    }

    /// Full request context of the last assistant turn versus the selected
    /// model's limit. The same 20k context appears on every reply in a long
    /// chat, so this drives a warning near the limit instead of a permanent
    /// composer readout. Tapping the composer ring opens the breakdown popover.
    ///
    /// Memoized on the transcript revision: the body reads it twice per frame
    /// (warning strip + composer meter) and each read used to walk the whole
    /// transcript backwards.
    @State private var contextUsageMemo = ContextUsageMemo()

    private var contextUsage: (used: Double, limit: Double?, tokens: MessageTokens?)? {
        let effectiveModel = store.selectedModel
            ?? (store.serverDefaultModel.isEmpty ? nil : store.serverDefaultModel)
        let limit = providers.contextLimit(for: effectiveModel)
        return contextUsageMemo.usage(
            messages: store.messages,
            revision: store.transcriptRevision,
            limit: limit,
            hasLimit: limit != nil
        )
    }

    private var contextWarning: String? {
        guard let usage = contextUsage,
              let limit = usage.limit, limit > 0 else { return nil }
        let ratio = min(max(usage.used / limit, 0), 1)
        guard ratio >= 0.8 else { return nil }
        return String(
            format: NSLocalizedString("Context is %d%% full — compact the conversation to keep replies reliable.", comment: "context warning above composer"),
            Int((ratio * 100).rounded())
        )
    }

    /// Derived transcript rows (day dividers, merged reasoning, grouped tool
    /// runs, model-change notices), memoized so a streaming delta re-folds
    /// only the tail instead of walking the whole conversation. The cache is
    /// keyed by `store.transcriptRevision`, which bumps on every mutation.
    private var messageRows: [MessageRow] {
        if searchQuery.isEmpty {
            return transcriptRows.rows(for: store.messages, revision: store.transcriptRevision)
        }
        return transcriptRows.rows(
            for: visibleMessages,
            revision: store.transcriptRevision,
            decorations: false
        )
    }

    /// ⌘F match list, memoized per revision/query so every keystroke and every
    /// streamed delta does not rescan the whole transcript.
    private var visibleMessages: [MessageRecord] {
        guard !searchQuery.isEmpty else { return store.messages }
        return transcriptRows.matches(
            in: store.messages,
            query: searchQuery,
            revision: store.transcriptRevision
        )
    }


    @ViewBuilder
    private func messageRowView(_ row: MessageRow) -> some View {
        if let date = row.message.info.createdDate, row.isDateDivider {
            TimelineDivider(text: conversationDateLabel(date))
        }
        if let notice = row.modelChangeNotice {
            TimelineDivider(text: notice, symbol: "cube")
        }
        if row.isCompaction {
            TimelineDivider(
                text: NSLocalizedString("Context compacted", comment: "timeline divider for a server-side context compaction"),
                symbol: "arrow.down.right.and.arrow.up.left"
            )
        }
        VStack(alignment: .leading, spacing: 8) {
            MessageBubble(
                message: row.message,
                selectionID: row.message.id,
                isStreaming: StreamRenderText.shouldTypewrite(
                    row.message,
                    isSending: store.isSending,
                    isLast: row.message.id == store.messages.last?.id
                ),
                searchQuery: searchQuery,
                aggregatedThinking: row.thinking?.anchorID == row.message.id ? row.thinking?.text : nil,
                suppressInlineReasoning: row.thinking != nil,
                groupedTools: row.tools?.anchorID == row.message.id ? row.tools?.parts : nil,
                suppressInlineTools: row.tools != nil,
                showFooter: row.showRunFooter,
                forceRenderForRunFooter: row.showRunFooter,
                isLastMessage: row.message.id == store.messages.last?.id,
                isTurnStart: row.isTurnStart,
                // Passed as props (not read off the store/providers environment)
                // so a draft keystroke or any other @Published change does not
                // re-evaluate every bubble's body.
                isSending: store.isSending,
                resolvedModelName: resolvedModelName(for: row.message),
                toolCardContext: ToolCardContext(
                    isSending: store.isSending,
                    pendingQuestions: store.pendingQuestions,
                    selectedSessionID: store.selectedSessionID
                ),
                onEdit: { Task { await store.editMessage(row.message) } },
                onRevert: { Task { await store.revert(to: row.message) } },
                onRegenerate: { Task { await store.regenerateLastResponse() } },
                // Not @AppStorage inside the bubble: passing the value in lets it
                // participate in `==`, so `.equatable()` below correctly re-renders
                // on a font-size change while skipping rows whose inputs are equal
                // (a keystroke then costs O(1) per unchanged bubble, not a body
                // re-evaluation).
                chatFontSize: AppSettings.chatFontSize,
                showsActions: !StreamRenderText.shouldTypewrite(
                    row.message,
                    isSending: store.isSending,
                    isLast: row.message.id == store.messages.last?.id
                ) && messageActions.hoveredMessageID == row.message.id,
                onHoverChanged: { inside in
                    messageActions.setHover(inside, for: row.message.id)
                },
                onRowDisappear: { [weak messageActions] in
                    messageActions?.clearHover(for: row.message.id)
                }
            )
            .equatable()
            .id(row.message.id)
            if let sessionID = store.selectedSessionID,
               let summary = store.fileChangeSummary(for: sessionID, messageID: row.message.id) {
                FileChangeCard(
                    summary: summary,
                    onRevert: { Task { await store.unrevert() } },
                    onShowChanges: {
                        openWorkPanelTab(.review)
                        Task { await store.loadDiff() }
                    }
                )
                .frame(maxWidth: contentMaxWidth, alignment: .leading)
            }
        }
    }

    /// Resolve the footer's model display name for one message. Mirrors the old
    /// in-bubble lookup (`providerID/modelID` → display name → pretty name,
    /// falling back to the raw id) but is computed in the parent so the bubble
    /// itself no longer observes `ProviderStore`.
    private func resolvedModelName(for message: MessageRecord) -> String? {
        guard let modelID = message.info.modelID else { return nil }
        let identifier = [message.info.providerID, modelID].compactMap { $0 }.joined(separator: "/")
        return providers.modelDisplayName(for: identifier, fuzzyModel: modelID)
            .map(prettyModelName)
            ?? modelID
    }

    /// Enter (next) / Shift+Enter (previous) cycle through the matches.
    private func jumpSearch(_ direction: Int) {
        let matches = visibleMessages
        guard !matches.isEmpty else { return }
        searchMatchIndex = (searchMatchIndex + direction + matches.count) % matches.count
        searchJumpTick += 1
    }

    /// The model the picker resolves to: the explicit pick, or the server's
    /// configured default while the session follows "Server default".
    private var resolvedModelChoice: ModelChoice? {
        let id = store.selectedModel ?? providers.defaultModel
        guard !id.isEmpty else { return nil }
        return providers.allModelChoices.first { $0.id == id }
    }

    private var serverDefaultMenuLabel: String {
        let base = NSLocalizedString("Server default", comment: "")
        guard let choice = resolvedModelChoice, store.selectedModel == nil else {
            return base
        }
        return "\(base) · \(prettyModelName(choice.name))"
    }

    private var selectedModelLabel: String {
        if let choice = resolvedModelChoice {
            return prettyModelName(choice.name)
        }
        return Self.fallbackModelLabel(for: store.selectedModel)
            ?? NSLocalizedString("Server default", comment: "")
    }

    /// While the provider catalog is still loading, show the saved model id
    /// instead of briefly claiming the session reverted to "Server default".
    nonisolated static func fallbackModelLabel(for id: String?) -> String? {
        guard let id, !id.isEmpty else { return nil }
        let modelID = id.split(separator: "/", maxSplits: 1).last.map(String.init) ?? id
        return prettyModelName(modelID)
    }

    private var selectedModelProvider: String? {
        resolvedModelChoice?.provider
    }

    private var selectedEffortLabel: String {
        let value = store.selectedVariant.map(effortLabel) ?? NSLocalizedString("Default", comment: "default level")
        return String(format: NSLocalizedString("Effort: %@", comment: ""), value)
    }

    /// The model whose variants drive the effort picker. When the session is
    /// on "Server default", resolve the configured default model so the
    /// selector does not disappear in brand-new sessions.
    private var effortModelID: String? {
        store.selectedModel ?? (providers.defaultModel.isEmpty ? nil : providers.defaultModel)
    }

    private var effortVariants: [String] {
        providers.variants(for: effortModelID)
    }

    private func effortLabel(_ variant: String) -> String {
        MessageBubble.effortLabelShared(variant)
    }

    private func selectEffort(_ variant: String?) {
        // A variant is only meaningful for a concrete model. Pin the
        // currently-effective model before applying it.
        if store.selectedModel == nil, let resolved = effortModelID {
            store.selectedModel = resolved
        }
        store.selectedVariant = variant
        focusTrigger += 1
    }

    /// Composer model picker: a Codex-style popover anchored above the model
    /// button, with type-to-filter and a compact single-column list.
    private var composerModelMenu: some View {
        Button {
            modelQuery = ""
            showModelPicker = true
        } label: {
            HStack(spacing: 4) {
                Text(selectedModelLabel)
                    .lineLimit(1)
                if let provider = selectedModelProvider, !selectedModelLabel.contains("·") {
                    Text(provider)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .font(.system(size: ChatTypography.meta(chatFontSize), weight: .medium))
            .foregroundStyle(.primary)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(-1)
        .help(NSLocalizedString("Choose model for this session", comment: ""))
        .accessibilityLabel(Text(NSLocalizedString("Choose model for this session", comment: "")))
        .popover(isPresented: $showModelPicker, arrowEdge: .bottom) {
            modelPickerContent
        }
    }

    private var modelPickerContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
                ModelPickerSearchField(text: $modelQuery) {
                    pickFirstModelResult()
                }
                if !modelQuery.isEmpty {
                    Button { modelQuery = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
                Divider()
                    .frame(height: 14)
                Button {
                    showModelPicker = false
                    ContentView.openModelsSettings()
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(NSLocalizedString("Manage models and providers", comment: ""))
                Divider()
                    .frame(height: 14)
                Button {
                    showModelPicker = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(NSLocalizedString("Close model picker", comment: ""))
                .accessibilityLabel(Text(NSLocalizedString("Close model picker", comment: "")))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Theme.chromeFill, in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 10)
            .padding(.top, 10)
            Divider()
                .padding(.top, 8)

            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(modelPickerEntries) { entry in
                        switch entry {
                        case .serverDefault:
                            ModelPickerRowView(
                                name: serverDefaultMenuLabel,
                                provider: nil,
                                contextWindow: 0,
                                reasoning: false,
                                selected: store.selectedModel == nil
                            ) {
                                pickModel(nil)
                            }
                        case .divider:
                            Divider()
                                .frame(maxWidth: .infinity)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                        case .header(let title):
                            pickerSectionHeader(title)
                        case .model(_, let id, let name, let provider, let contextWindow, let reasoning):
                            ModelPickerRowView(
                                name: name,
                                provider: provider,
                                contextWindow: contextWindow,
                                reasoning: reasoning,
                                selected: id == store.selectedModel
                            ) {
                                pickModel(id)
                            }
                        }
                    }

                    if filteredModelGroups.isEmpty {
                        Text(String(format: NSLocalizedString("No models match “%@”", comment: ""), modelQuery))
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 4)
            }
            .frame(height: modelPickerListHeight)
        }
        .frame(width: 400)
        .padding(.bottom, 6)
        .onExitCommand { showModelPicker = false }
    }

    /// Enter in the search field picks the first visible row, matching the
    /// command-palette style of the rest of the app.
    private func pickFirstModelResult() {
        if modelQuery.isEmpty, let first = recentModelChoices.first {
            pickModel(first.id)
            return
        }
        if let first = filteredModelGroups.first?.choices.first {
            pickModel(first.id)
        }
    }

    private var modelPickerEntries: [ModelPickerEntry] {
        var entries: [ModelPickerEntry] = [.serverDefault, .divider("top")]
        if modelQuery.isEmpty, !recentModelChoices.isEmpty {
            entries.append(.header(NSLocalizedString("Recent", comment: "model picker")))
            entries.append(contentsOf: recentModelChoices.map { choice in
                .model(
                    scope: "recent",
                    id: choice.id,
                    name: choice.name,
                    provider: choice.provider,
                    contextWindow: choice.contextWindow,
                    reasoning: choice.reasoning
                )
            })
            entries.append(.divider("recent"))
        }
        for group in filteredModelGroups {
            entries.append(.header(group.provider))
            entries.append(contentsOf: group.choices.map { choice in
                .model(
                    scope: "group-\(group.provider)",
                    id: choice.id,
                    name: choice.name,
                    provider: nil,
                    contextWindow: choice.contextWindow,
                    reasoning: choice.reasoning
                )
            })
        }
        return entries
    }

    private var modelPickerListHeight: CGFloat {
        var height: CGFloat = 8
        for entry in modelPickerEntries {
            switch entry {
            case .serverDefault:
                height += 32
            case .divider(_):
                height += 11
            case .header(_):
                height += 24
            case .model(_, _, _, let provider, _, _):
                height += provider?.isEmpty == false ? 42 : 32
            }
        }
        if filteredModelGroups.isEmpty {
            height += 42
        }
        return min(max(height, 44), 420)
    }

    private var recentModelChoices: [ModelChoice] {
        let recentIDs = Set(AppSettings.recentModels)
        return providers.allModelChoices
            .filter { recentIDs.contains($0.id) }
            .sorted { left, right in
                let leftIndex = AppSettings.recentModels.firstIndex(of: left.id) ?? Int.max
                let rightIndex = AppSettings.recentModels.firstIndex(of: right.id) ?? Int.max
                return leftIndex < rightIndex
            }
    }

    private var filteredModelGroups: [ModelGroup] {
        let query = modelQuery.trimmingCharacters(in: .whitespaces)
        return Self.groupModelChoices(
            providers.allModelChoices,
            query: query,
            recentIDs: AppSettings.recentModels
        )
    }

    /// The catalog may advertise hundreds of providers/models SwiftUI would
    /// otherwise build into one sheet. Keep the unfiltered view bounded and
    /// pin the signed-in provider plus recently used models to the front.
    nonisolated static func groupModelChoices(
        _ choices: [ModelChoice],
        query: String,
        recentIDs: [String]
    ) -> [ModelGroup] {
        let maxModelsPerProvider = 40
        let maxVisibleModelGroups = 12
        let matching: [ModelChoice]
        if query.isEmpty {
            matching = choices
        } else {
            matching = choices.filter {
                $0.name.localizedCaseInsensitiveContains(query)
                    || $0.provider.localizedCaseInsensitiveContains(query)
                    || $0.id.localizedCaseInsensitiveContains(query)
            }
        }
        let recent = Set(recentIDs)
        let recentOrder = Dictionary(
            recentIDs.enumerated().map { ($0.element, $0.offset) },
            uniquingKeysWith: min
        )
        let groups = Dictionary(grouping: matching, by: \.provider)
            .map { provider, models in
                let sorted = models.sorted { left, right in
                    let leftRecent = recentOrder[left.id]
                    let rightRecent = recentOrder[right.id]
                    if leftRecent != nil || rightRecent != nil {
                        return (leftRecent ?? Int.max) < (rightRecent ?? Int.max)
                    }
                    return left.name < right.name
                }
                let visible = query.isEmpty ? Array(sorted.prefix(maxModelsPerProvider)) : sorted
                return ModelGroup(provider: provider, choices: visible)
            }
            .sorted { $0.provider < $1.provider }
        guard query.isEmpty else { return groups }
        let pinned = groups.filter { group in
            group.provider == "deveco" || group.choices.contains { recent.contains($0.id) }
        }
        let pinnedProviders = Set(pinned.map(\.provider))
        let rest = groups.filter { !pinnedProviders.contains($0.provider) }
        return Array((pinned + rest).prefix(maxVisibleModelGroups))
    }

    private func pickerSectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.tertiary)
            .textCase(.uppercase)
            .padding(.horizontal, 8)
            .padding(.top, 8)
            .padding(.bottom, 3)
    }

    private func pickModel(_ id: String?) {
        store.selectedModel = id
        if let id {
            AppSettings.rememberRecentModel(id)
        }
        focusTrigger += 1
        showModelPicker = false
    }

    private var composerEffortMenu: some View {
        Menu {
            Button {
                selectEffort(nil)
            } label: {
                Text(NSLocalizedString("Default", comment: "default level"))
            }
            Divider()
            ForEach(effortVariants, id: \.self) { variant in
                Button {
                    selectEffort(variant)
                } label: {
                    Text(effortLabel(variant))
                }
            }
        } label: {
            Text(selectedEffortLabel)
                .lineLimit(1)
                .font(.system(size: ChatTypography.meta(chatFontSize), weight: .medium))
                .foregroundStyle(.primary)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(NSLocalizedString("Reasoning effort for this model", comment: ""))
    }

    /// DevEco Code exposes modes as primary agents. The server is the source
    /// of truth: show what it actually supports, then the built-in modes the
    /// bundled CLI knows about but this server version may not expose.
    private static let knownModeIDs = ["build", "plan", "goal", "ask"]

    private var availableModeAgents: [AgentInfo] {
        let serverAgents = tooling.agents.filter { agent in
            (agent.hidden ?? false) == false && (agent.mode ?? "primary") == "primary"
        }
        let byID = Dictionary(serverAgents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return Self.knownModeIDs.compactMap { id in
            byID[id] ?? AgentInfo(
                id: id,
                model: nil,
                description: nil,
                system: nil,
                mode: "primary",
                hidden: false,
                color: nil,
                steps: nil
            )
        }
    }

    private func modeIsAvailable(_ id: String) -> Bool {
        id == "build" || tooling.agents.contains {
            $0.id == id && ($0.hidden ?? false) == false && ($0.mode ?? "primary") == "primary"
        }
    }

    private func modeLabel(_ id: String) -> String {
        switch id {
        case "build": return NSLocalizedString("Mode: Build", comment: "DevEco Code mode")
        case "plan": return NSLocalizedString("Mode: Plan", comment: "DevEco Code mode")
        case "goal": return NSLocalizedString("Mode: Goal", comment: "DevEco Code mode")
        case "ask": return NSLocalizedString("Mode: Ask", comment: "DevEco Code mode")
        default: return id.capitalized
        }
    }

    private func modeDescription(_ id: String) -> String {
        switch id {
        case "build":
            return NSLocalizedString("Mode help: Build", comment: "DevEco Code mode")
        case "plan":
            return NSLocalizedString("Mode help: Plan", comment: "DevEco Code mode")
        case "goal":
            return NSLocalizedString("Mode help: Goal", comment: "DevEco Code mode")
        case "ask":
            return NSLocalizedString("Mode help: Ask", comment: "DevEco Code mode")
        default:
            return tooling.agents.first { $0.id == id }?.description ?? ""
        }
    }

    private var selectedModeLabel: String {
        modeLabel(store.selectedAgent ?? "build")
    }

    /// Access mode sits on the composer's left, next to "+", like Codex.
    /// It writes real session permission rules, so the label always reflects
    /// what the server will actually do with the next tool call.
    private var composerAccessMenu: some View {
        Menu {
            ForEach(SessionAccessMode.allCases) { mode in
                Button {
                    Task { await store.setAccessMode(mode) }
                } label: {
                    if store.accessMode == mode {
                        Label(mode.label, systemImage: "checkmark")
                    } else {
                        Text(mode.label)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: store.accessMode.symbol)
                    .font(.system(size: 10, weight: .semibold))
                Text(store.accessMode.shortLabel)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .foregroundColor(store.accessMode == .allowAll ? .orange : .primary)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(store.accessMode == .allowAll ? Color.orange.opacity(0.22) : Color.clear)
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(store.selectedSessionID == nil)
        .help(store.accessMode.help)
    }

    /// Changes the agent made in the selected session, shown just above the
    /// composer the way Codex surfaces its working-tree delta. It is derived
    /// from `session.diff` snapshots, which already feed the sidebar badge
    /// and the Review panel, so no extra server call is needed.
    @ViewBuilder
    private var changeSummaryPill: some View {
        if let sessionID = store.selectedSessionID {
            let fileCount = store.changedFileCount(for: sessionID)
            if fileCount > 0 {
                let totals = store.diffLineTotals(for: sessionID)
                let label = String(
                    format: NSLocalizedString("%lld files changed", comment: "composer change summary"),
                    fileCount
                )
                let help = NSLocalizedString("Show file changes", comment: "composer change summary tooltip")
                Button {
                    openWorkPanelTab(.review)
                    Task { await store.loadDiff() }
                } label: {
                    HStack(spacing: 6) {
                        Text(label)
                        Text("+\(totals.added)")
                            .foregroundStyle(Theme.diffAdded)
                        Text("-\(totals.deleted)")
                            .foregroundStyle(Theme.diffRemoved)
                    }
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Theme.refinedCardFill, in: Capsule())
                    .overlay(Capsule().stroke(Theme.hairline))
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 24)
                .padding(.bottom, 2)
                .help(help)
                .accessibilityLabel(Text("\(label), +\(totals.added), -\(totals.deleted)"))
            }
        }
    }

    /// Floating pill shown while the user is reading history: jumps back to
    /// the tail and resumes stream following.
    private func backToLatestButton(_ proxy: ScrollViewProxy) -> some View {
        Button {
            isNearBottom = true
            withAnimation(.easeOut(duration: 0.2)) {
                if let last = store.messages.last?.id {
                    proxy.scrollTo(last, anchor: .bottom)
                }
            }
        } label: {
            Label(NSLocalizedString("Back to latest", comment: ""), systemImage: "arrow.down.circle.fill")
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().stroke(Theme.softStroke))
        .shadow(color: Theme.composerShadow, radius: 6, y: 2)
        .padding(.bottom, 14 + queuedPromptsInset)
        .help(NSLocalizedString("Back to latest", comment: ""))
    }

    /// The queue strip sits between the transcript and the composer, outside
    /// the ScrollView. Lift the floating pill by the strip's height so the two
    /// never overlap.
    private var queuedPromptsInset: CGFloat {
        guard !store.queuedPrompts.isEmpty else { return 0 }
        // Measured instead of assuming a row height: long attachment labels
        // and font-size changes made a hard-coded 34pt drift out of sync.
        return queuedStripHeight
    }

    /// An attachment-only prompt has no text; show its filenames so the
    /// queued row is not a blank line with only a paperclip count.
    private func queuedDisplayText(_ queued: SessionStore.QueuedPrompt) -> String {
        if !queued.text.isEmpty { return queued.text }
        let names = queued.attachments.compactMap(\.filename)
        if names.isEmpty {
            return NSLocalizedString("Attachment", comment: "queued attachment-only prompt")
        }
        return names.joined(separator: ", ")
    }

    private var sessionArea: some View {
        VStack(spacing: 0) {
            if store.needsConsent {
                ConsentCard(
                    agreement: store.productAgreement,
                    isAccepting: store.isAcceptingConsent,
                    onAccept: {
                        Task { await store.acceptConsent() }
                    }
                )
                Divider()
            }

            if !store.todos.isEmpty {
                TodoPanel(todos: store.todos)
                Divider()
            }

            if let session = store.selectedSession, session.isReverted {
                HStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .foregroundStyle(.orange)
                    Text(NSLocalizedString("Session is reverted to an earlier message; new prompts continue from there.", comment: ""))
                        .font(.caption)
                    Spacer()
                    Button(NSLocalizedString("Unrevert", comment: "")) {
                        Task { await store.unrevert() }
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Theme.bannerWarning)
                Divider()
            }

            ScrollViewReader { proxy in
                ScrollView {
                    Group {
                        if store.isLoadingMessages && store.messages.isEmpty && searchQuery.isEmpty {
                            VStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(NSLocalizedString("Loading conversation…", comment: ""))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 80)
                        } else if store.messages.isEmpty && searchQuery.isEmpty {
                            if store.isSelectedSessionVanished {
                                unavailableConversationState
                            } else {
                                newConversationState
                            }
                        } else {
                            // The hover strip now lives inside each message
                            // row, so the inter-message gap is reduced by the
                            // strip's height to keep the visual rhythm.
                            // Widened from 8: adjacent turns ran together once
                            // the bubbles lost their card chrome.
                            LazyVStack(alignment: .leading, spacing: 14) {
                                ForEach(messageRows, id: \.message.id) { row in
                                    messageRowView(row)
                                }
                                if !searchQuery.isEmpty && visibleMessages.isEmpty {
                                    Text(String(format: NSLocalizedString("No messages match “%@”", comment: ""), searchQuery))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                // Failures belong to the turn that failed, so
                                // they render at the tail of the transcript
                                // (Codex-style) instead of a full-width strip.
                                if let error = store.inlineError,
                                   error.sessionID == store.selectedSessionID,
                                   searchQuery.isEmpty {
                                    InlineErrorBubble(error: error) {
                                        store.retryLastPrompt()
                                    }
                                    .id(Self.inlineErrorAnchor)
                                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 18)
                    .padding(.bottom, 26)
                    .frame(maxWidth: contentMaxWidth)
                    .frame(maxWidth: .infinity)
                    .background(ScrollTracker { near, fits in
                        isNearBottom = near
                        transcriptFitsViewport = fits
                    })
                    .onHover { inside in
                        messageActions.setTranscriptHover(inside)
                    }
                    .background(ScrollProgressTracker { progress in
                        transcriptScrollProgress = progress
                    })
                }
                .coordinateSpace(name: "chatScroll")
                .overlay(alignment: .bottom) {
                    if !isNearBottom, !transcriptFitsViewport, !store.messages.isEmpty, searchQuery.isEmpty {
                        backToLatestButton(proxy)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                }
                .overlay(alignment: .trailing) {
                    if !transcriptFitsViewport, !visibleMessages.isEmpty, searchQuery.isEmpty {
                        Button {
                            withAnimation(.easeInOut(duration: 0.12)) {
                                isOverviewHovered.toggle()
                            }
                        } label: {
                            Color.clear
                                .frame(width: 12, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .opacity(0)
                        .accessibilityLabel(Text(NSLocalizedString("Conversation overview", comment: "")))
                        transcriptOverview(proxy)
                            .padding(.trailing, 8)
                            .transition(.opacity)
                            .onHover { inside in
                                isOverviewHovered = inside
                            }
                    }
                }
                .animation(.easeInOut(duration: 0.15), value: isNearBottom)
                .onChange(of: store.transcriptRevision) { _ in
                    guard isNearBottom, !transcriptFitsViewport, autoScroll,
                          searchQuery.isEmpty, let last = store.messages.last?.id else { return }
                    proxy.scrollTo(last, anchor: .bottom)
                }
                .onChange(of: store.messages.count) { _ in
                    guard isNearBottom, !transcriptFitsViewport, autoScroll,
                          searchQuery.isEmpty, let last = store.messages.last?.id else { return }
                    proxy.scrollTo(last, anchor: .bottom)
                }
                .onChange(of: store.inlineError?.id) { errorID in
                    guard errorID != nil, searchQuery.isEmpty else { return }
                    // Only follow the error when the user is already reading
                    // the tail. Yanking someone who scrolled up to reread
                    // history is worse than letting the "Back to latest" pill
                    // signal that something new arrived below.
                    guard isNearBottom else { return }
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(Self.inlineErrorAnchor, anchor: .bottom)
                    }
                }
                .onChange(of: searchQuery) { query in
                    // Jump to the first matching message when searching.
                    searchMatchIndex = 0
                    guard !query.isEmpty,
                          let first = visibleMessages.first else { return }
                    proxy.scrollTo(first.id, anchor: .top)
                }
                .onChange(of: visibleMessages.count) { count in
                    // Streaming can remove the message the index pointed at
                    // (or the match set can shrink), leaving the "n/m" label
                    // and the jump target out of range.
                    if count == 0 {
                        searchMatchIndex = 0
                    } else if searchMatchIndex >= count {
                        searchMatchIndex = count - 1
                    }
                }
                .onChange(of: searchJumpTick) { _ in
                    guard searchMatchIndex < visibleMessages.count else { return }
                    proxy.scrollTo(visibleMessages[searchMatchIndex].id, anchor: .center)
                }
                .onReceive(NotificationCenter.default.publisher(for: .scrollTranscriptToTop)) { note in
                    guard NotificationCenter.isForThisWindow(note, windowNumber),
                          let first = store.messages.first?.id else { return }
                    isNearBottom = false
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(first, anchor: .top)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .scrollTranscriptToBottom)) { note in
                    guard NotificationCenter.isForThisWindow(note, windowNumber),
                          let last = store.messages.last?.id else { return }
                    isNearBottom = true
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(last, anchor: .bottom)
                    }
                }
                .onChange(of: store.selectedSessionID) { _ in
                    transcriptDetail.dismiss()
                    messageActions.clear()
                    // The scroll view is reused across sessions, so the
                    // previous transcript's offset carries over. A new
                    // session with the same message count never fires the
                    // count-based follower below, leaving the user parked
                    // mid-history instead of on the newest message.
                    DispatchQueue.main.async {
                        guard let last = store.messages.last?.id else { return }
                        proxy.scrollTo(last, anchor: .bottom)
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if let presentation = transcriptDetail.presentation {
                    TranscriptDetailPanel(presentation: presentation) {
                        transcriptDetail.dismiss()
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 12)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .animation(.easeOut(duration: 0.15), value: transcriptDetail.presentation?.id)

            if !store.queuedPrompts.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(store.queuedPrompts) { queued in
                        HStack(spacing: 8) {
                            Image(systemName: "clock")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Text(queuedDisplayText(queued))
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if !queued.attachments.isEmpty {
                                Label("\(queued.attachments.count)", systemImage: "paperclip")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.tertiary)
                                    .help(NSLocalizedString("Queued attachments", comment: ""))
                            }
                            Spacer(minLength: 6)
                            // Reorder inline: a second control row used to make
                            // every queued prompt two lines tall.
                            Button {
                                store.moveQueuedUp(queued.id)
                            } label: {
                                Image(systemName: "chevron.up")
                                    .font(.system(size: 9, weight: .semibold))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.tertiary)
                            .disabled(store.queuedPrompts.first?.id == queued.id)
                            Button {
                                store.moveQueuedDown(queued.id)
                            } label: {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.tertiary)
                            .disabled(store.queuedPrompts.last?.id == queued.id)
                            Button {
                                store.editQueued(queued)
                                focusTrigger += 1
                            } label: {
                                Image(systemName: "pencil")
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.tertiary)
                            .help(NSLocalizedString("Edit queued prompt", comment: ""))
                            Button {
                                Task { await store.sendQueuedNow(queued) }
                            } label: {
                                Image(systemName: "paperplane.fill")
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.tertiary)
                            .help(NSLocalizedString("Send now — stops the current generation", comment: ""))
                            Button {
                                store.removeQueued(queued)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.tertiary)
                            .help(NSLocalizedString("Remove queued prompt", comment: ""))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Theme.subtleFill, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 4)
                .padding(.bottom, 2)
                .frame(maxWidth: contentMaxWidth, alignment: .leading)
                // Keep the strip at its natural height: without this the
                // flexible ScrollView above squeezes it and the composer
                // clips the row in half.
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(key: QueuedStripHeightKey.self, value: geo.size.height)
                    }
                )
            }

            // Asks and approvals sit next to the composer, where the user is
            // already looking; at the top of the transcript they were easy to
            // miss and pushed the conversation down when they appeared.
            //
            // Filter by the visible session *before* deciding whether to draw
            // the block. The old code tested the global lists, so a request
            // belonging to a background chat rendered an empty VStack plus its
            // padding — a mystery 8pt gap that appeared and vanished as other
            // sessions were approved.
            let sessionPermissions = store.pendingPermissions.filter {
                $0.sessionID == store.selectedSessionID
            }
            let sessionQuestions = store.pendingQuestions.filter {
                $0.sessionID == store.selectedSessionID
            }
            if !sessionPermissions.isEmpty || !sessionQuestions.isEmpty {
                VStack(spacing: 8) {
                    if let request = sessionPermissions.first {
                        PermissionCardView(request: request, pendingCount: sessionPermissions.count)
                    }
                    if let request = sessionQuestions.first {
                        QuestionBanner(request: request, store: store)
                            // A new ask must not inherit the previous card's
                            // picks: `selections` is keyed by question index,
                            // so without a fresh identity the next request
                            // looked pre-answered and could be submitted with
                            // stale choices.
                            .id(request.id)
                    }
                }
                // Match the composer's column: a full-bleed card across the
                // whole window read as a broken layout.
                .frame(maxWidth: contentMaxWidth)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24)
                .padding(.top, 6)
                .padding(.bottom, 2)
            }

            changeSummaryPill

            VStack(spacing: 8) {
                ComposerPalette(
                    composer: store.composer,
                    model: paletteModel,
                    onAttachMention: attachMention,
                    onApplyCompletion: applyCompletion
                )
                if let warning = contextWarning {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                        Text(warning)
                            .font(.system(size: 12))
                        Spacer(minLength: 0)
                        Button(NSLocalizedString("Compact", comment: "compact conversation button")) {
                            Task { await store.compact() }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .disabled(store.isCompacting || store.isSending)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Theme.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .frame(maxWidth: contentMaxWidth)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 24)
                }
                VStack(spacing: 0) {
                    if store.isSending || store.retryInfo != nil {
                        ComposerActivityStatus()
                    }
                    if !store.attachments.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(store.attachments) { attachment in
                                    if let image = attachment.thumbnailImage {
                                        ZStack(alignment: .topTrailing) {
                                            Image(nsImage: image)
                                                .resizable()
                                                .aspectRatio(contentMode: .fill)
                                                .frame(width: 64, height: 64)
                                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 8)
                                                        .stroke(Theme.softStroke)
                                                )
                                            Button {
                                                store.removeAttachment(attachment)
                                            } label: {
                                                Image(systemName: "xmark.circle.fill")
                                                    .font(.system(size: 14))
                                                    .symbolRenderingMode(.palette)
                                                    .foregroundStyle(.white, .black.opacity(0.65))
                                            }
                                            .buttonStyle(.plain)
                                            .padding(3)
                                        }
                                        .help(attachment.filename ?? NSLocalizedString("image", comment: "attachment fallback"))
                                    } else {
                                        HStack(spacing: 6) {
                                            Image(systemName: attachment.mime.hasPrefix("image/") ? "photo" : "doc")
                                                .font(.caption)
                                                .foregroundStyle(Color.accentColor)
                                            Text(attachment.filename ?? (attachment.mime.hasPrefix("image/")
                                                 ? NSLocalizedString("image", comment: "attachment fallback")
                                                 : NSLocalizedString("file", comment: "attachment fallback")))
                                                .font(.system(size: 12))
                                                .lineLimit(1)
                                            Button {
                                                store.removeAttachment(attachment)
                                            } label: {
                                                Image(systemName: "xmark.circle.fill")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 4)
                                        .background(Theme.chipFill)
                                        .clipShape(RoundedRectangle(cornerRadius: 6))
                                    }
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.top, 10)
                        }
                    }

                    ComposerInput(composer: store.composer, enterSends: sendOnEnter,
                                  fontSize: chatFontSize,
                                  focusTrigger: focusTrigger,
                                  placeholder: NSLocalizedString("Write a message…", comment: ""),
                                  onHistoryUp: historyUp, onHistoryDown: historyDown,
                                  onArrowUp: handlePaletteUp, onArrowDown: handlePaletteDown,
                                  onTab: handlePaletteTab,
                                  onReturn: handlePaletteReturn,
                                  onPasteImage: { data in store.addImageAttachment(data: data) },
                                  onPasteFileURLs: { urls in addPastedFiles(urls) },
                                  onDragHover: { dragHover = $0 },
                                  onEscape: handleEscape,
                                  onSend: {
                                      store.send()
                                  })
                        .padding(.horizontal, 16)
                        .padding(.top, 8)

                    HStack(spacing: 8) {
                        Button {
                            chooseAttachments()
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .background(Theme.hoverFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .disabled(store.selectedSessionID == nil)
                        .help(NSLocalizedString("Attach files from the project", comment: ""))

                        composerAccessMenu

                        if let usage = contextUsage {
                            ContextMeter(used: usage.used, limit: usage.limit, tokens: usage.tokens)
                        }
                        Spacer(minLength: 8)
                        composerModelMenu
                        if !effortVariants.isEmpty {
                            composerEffortMenu
                        }
                        ComposerSendButton(composer: store.composer)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 12)
                }
                .background(Theme.composerFill)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .stroke(dragHover ? Color.accentColor : Theme.softStroke, lineWidth: dragHover ? 2 : 1)
                )
                .shadow(color: Theme.composerShadow, radius: 0, y: 0)
                .shadow(color: Theme.composerShadow, radius: 4, y: 2)
                .shadow(color: Theme.composerGlow, radius: 40, y: 8)
                .frame(maxWidth: contentMaxWidth)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24)
                .padding(.top, 10)
                .padding(.bottom, 18)
                .onAppear {
                    if !didAnnounceComposerReady {
                        didAnnounceComposerReady = true
                        Performance.signposter.emitEvent("Composer.ready")
                    }
                }
                .help(sendOnEnter
                      ? NSLocalizedString("Enter sends · Shift+Enter newline · ⌘⏎ sends · / for commands", comment: "")
                      : NSLocalizedString("⌘⏎ sends · / for commands", comment: ""))
            }
        }
        .onPreferenceChange(QueuedStripHeightKey.self) { height in
            queuedStripHeight = height
        }
        .onChange(of: store.composerFocusToken) { _ in
            // Edit & resend can refill the composer with text identical to
            // what was already typed. `draft` then does not change, leaving
            // focus wherever it was.
            if !store.isSending { focusTrigger += 1 }
        }
        .onChange(of: store.selectedSessionID) { _ in
            isNearBottom = true
            // A short previous transcript leaves this true. Carrying it into a
            // long one suppresses the automatic follow until the next layout
            // pass reports the real height, so reset it with the selection.
            transcriptFitsViewport = false
            transcriptScrollProgress = 1
            searchQuery = ""
            searchMatchIndex = 0
            showSearch = false
            // A picker left open on the previous session would filter the new
            // session's models with the old query.
            showModelPicker = false
            modelQuery = ""
            paletteModel.reset()
            historyIndex = nil
            draftBeforeHistory = ""
            focusTrigger += 1
        }
        .onChange(of: showSearch) { isOpen in
            if !isOpen {
                searchQuery = ""
                searchMatchIndex = 0
                searchFocused = false
            } else {
                DispatchQueue.main.async { searchFocused = true }
            }
        }
    }
}

private struct ModelPickerSearchField: View {
    @Binding var text: String
    let onSubmit: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField("Search models…", text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .focused($isFocused)
            .onSubmit(onSubmit)
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    isFocused = true
                }
            }
    }
}

private enum ModelPickerEntry: Identifiable {
    case serverDefault
    case divider(String)
    case header(String)
    case model(
        scope: String,
        id: String,
        name: String,
        provider: String?,
        contextWindow: Int,
        reasoning: Bool
    )

    var id: String {
        switch self {
        case .serverDefault:
            return "server-default"
        case .divider(let name):
            return "divider-\(name)"
        case .header(let title):
            return "header-\(title)"
        case .model(let scope, let id, _, _, _, _):
            return "model-\(scope)-\(id)"
        }
    }
}

private struct ModelPickerRowView: View {
    let name: String
    let provider: String?
    let contextWindow: Int
    let reasoning: Bool
    let selected: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(.system(size: 13))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let provider, !provider.isEmpty {
                        Text(provider)
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if contextWindow > 0 {
                    Text(compactTokenCount(Double(contextWindow)))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
                if reasoning {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10))
                        .foregroundStyle(.purple)
                        .help(NSLocalizedString("Reasoning model", comment: "model badge"))
                }
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isHovering ? Theme.hoverFill : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

/// Single non-modal detail surface for Thinking and Execution disclosures.
/// It floats above the transcript instead of changing transcript layout, and
/// stays inside the main window so VoiceOver and keyboard focus can reach it.
private struct TranscriptDetailPanel: View {
    let presentation: TranscriptDetailCoordinator.Presentation
    let onClose: () -> Void

    @AppStorage(AppSettings.Keys.chatFontSize)
    private var chatFontSize = 14.0

    private var isThinking: Bool {
        presentation.thinkingText != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: isThinking ? "brain" : "terminal")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(presentation.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 12)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(NSLocalizedString("Close details", comment: ""))
                .accessibilityLabel(Text(NSLocalizedString("Close details", comment: "")))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            Divider()

            ScrollView(.vertical, showsIndicators: false) {
                if let text = presentation.thinkingText {
                    Text(text)
                        .font(.system(size: ChatTypography.meta(chatFontSize)))
                        .lineSpacing(ChatTypography.lineSpacing(chatFontSize))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(presentation.toolParts) { part in
                            ToolCardView(
                                part: part,
                                context: presentation.toolContext
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                }
            }
            .frame(maxHeight: 300)
        }
        .frame(maxWidth: 620)
        .background(Theme.detailPanelFill)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Theme.refinedCardStroke)
        )
        .shadow(color: .black.opacity(0.22), radius: 16, y: 6)
    }
}

/// Memoizes the composer's context readout. Both the warning strip and the
/// meter ask for it on every frame, and finding it means walking the
/// transcript backwards to the newest assistant turn that reported context —
/// pointless work while an unrelated part of the view re-renders.
final class ContextUsageMemo {
    private struct Result {
        let used: Double
        let tokens: MessageTokens?
    }

    private var revision = Int.min
    private var hasLimit = false
    private var cached: Result?

    func usage(
        messages: [MessageRecord],
        revision: Int,
        limit: Double?,
        hasLimit: Bool
    ) -> (used: Double, limit: Double?, tokens: MessageTokens?)? {
        if revision == self.revision, hasLimit == self.hasLimit {
            guard let result = cached else { return nil }
            return (result.used, limit, result.tokens)
        }

        let lastAssistant = messages.last(where: { $0.info.role == "assistant" })
        let tokens: MessageTokens?
        if let context = lastAssistant?.info.tokens?.contextUsed, context > 0 {
            tokens = lastAssistant?.info.tokens
        } else if let previous = messages.reversed().dropFirst(
            lastAssistant == nil ? 0 : 1
        ).first(where: { $0.info.role == "assistant" && ($0.info.tokens?.contextUsed ?? 0) > 0 }) {
            tokens = previous.info.tokens
        } else {
            tokens = lastAssistant?.info.tokens
        }
        let used = tokens?.contextUsed ?? 0
        let result = hasLimit || used > 0 ? Result(used: used, tokens: tokens) : nil

        self.revision = revision
        self.hasLimit = hasLimit
        cached = result
        guard let result else { return nil }
        return (result.used, limit, result.tokens)
    }
}

extension ChatView {
    private func transcriptOverview(_ proxy: ScrollViewProxy) -> some View {
        TranscriptOverview(
            messageCount: visibleMessages.count,
            progress: transcriptScrollProgress,
            onScrub: { progress in
                guard !visibleMessages.isEmpty else { return }
                let index = Int((progress * CGFloat(visibleMessages.count - 1)).rounded())
                proxy.scrollTo(visibleMessages[min(max(0, index), visibleMessages.count - 1)].id, anchor: .top)
            },
            visible: isOverviewHovered || isOverviewDragging,
            onDraggingChanged: { dragging in
                isOverviewDragging = dragging
            }
        )
    }
}

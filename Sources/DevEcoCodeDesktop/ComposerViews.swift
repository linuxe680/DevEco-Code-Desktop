import Combine
import SwiftUI

/// The NSTextView wrapper observes the composer model directly. ChatView no
/// longer reads `draft`, so a keystroke re-renders only this subtree instead
/// of the whole chat body.
struct ComposerInput: View {
    @ObservedObject var composer: ComposerModel
    var enterSends: Bool
    var fontSize: Double
    var focusTrigger: Int
    var placeholder: String
    var onHistoryUp: () -> Void
    var onHistoryDown: () -> Void
    var onArrowUp: () -> Bool
    var onArrowDown: () -> Bool
    var onTab: () -> Bool
    var onReturn: () -> Bool
    var onPasteImage: (Data) -> Void
    var onPasteFileURLs: ([URL]) -> Void
    var onDragHover: (Bool) -> Void
    var onEscape: () -> Void
    var onSend: () -> Bool

    /// Owned here, not by ChatView: the text view reports its height on every
    /// keystroke, and writing that into a parent @State rebuilt the transcript
    /// for a value only this subtree uses.
    @State private var inputHeight: CGFloat = ComposerHeightPolicy.minVisible

    var body: some View {
        ChatInput(
            text: $composer.draft,
            enterSends: enterSends,
            fontSize: fontSize,
            focusTrigger: focusTrigger,
            draftToken: composer.token,
            placeholder: placeholder,
            onHistoryUp: onHistoryUp,
            onHistoryDown: onHistoryDown,
            onArrowUp: onArrowUp,
            onArrowDown: onArrowDown,
            onTab: onTab,
            onReturn: onReturn,
            onPasteImage: onPasteImage,
            onPasteFileURLs: onPasteFileURLs,
            onDragHover: onDragHover,
            onEscape: onEscape,
            onContentHeight: { inputHeight = $0 },
            onSend: onSend
        )
        .frame(height: inputHeight)
    }
}

/// Send/stop control reads the draft itself so ChatView's body does not have
/// to subscribe to composer changes just to enable a button.
struct ComposerSendButton: View {
    @EnvironmentObject private var store: SessionStore
    @ObservedObject var composer: ComposerModel

    var body: some View {
        HStack(spacing: 6) {
            Button {
                if store.isSending {
                    store.abort()
                } else {
                    store.send()
                }
            } label: {
                let showsStop = store.isSending && !store.hasSendableComposerContent
                Image(systemName: showsStop ? "stop.fill" : "arrow.up")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Theme.userBubble)
                    .frame(width: 26, height: 26)
                    .background(
                        Circle().fill(
                            showsStop
                                ? Color.primary.opacity(0.85)
                                : Color.primary.opacity(store.hasSendableComposerContent ? 0.85 : 0.18)
                        )
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!store.hasSendableComposerContent && !store.isSending)
            .help(store.isSending && !store.hasSendableComposerContent
                  ? NSLocalizedString("Stop generating", comment: "")
                  : NSLocalizedString("Send message", comment: ""))
            .accessibilityLabel(Text(store.isSending && !store.hasSendableComposerContent
                  ? NSLocalizedString("Stop generating", comment: "")
                  : NSLocalizedString("Send message", comment: "")))

            if store.isSending {
                Button {
                    store.abort()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Theme.subtleFill))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(NSLocalizedString("Stop generating", comment: ""))
                .accessibilityLabel(Text(NSLocalizedString("Stop generating", comment: "")))
            }
        }
        .padding(.leading, 4)
        .keyboardShortcut(.return, modifiers: .command)
    }
}

/// File-mention / slash-command popup state. Kept outside ChatView so its
/// debounced file lookup and index resets do not rebuild the transcript.
@MainActor
final class ComposerPaletteModel: ObservableObject {
    @Published private(set) var mentionResults: [FsEntry] = []
    @Published var mentionIndex = 0
    @Published var paletteIndex = 0
    private var mentionDebounce: Task<Void, Never>?

    func reset() {
        mentionDebounce?.cancel()
        mentionDebounce = nil
        if !mentionResults.isEmpty { mentionResults = [] }
        mentionIndex = 0
        paletteIndex = 0
    }

    func draftChanged(_ draft: String, store: SessionStore) {
        if paletteIndex != 0 { paletteIndex = 0 }
        if mentionIndex != 0 { mentionIndex = 0 }
        updateMentionResults(draft: draft, store: store)
    }

    func updateMentionResults(draft: String, store: SessionStore) {
        mentionDebounce?.cancel()
        guard let token = ChatView.mentionToken(in: draft) else {
            if !mentionResults.isEmpty { mentionResults = [] }
            return
        }
        // Debounced: one fs/find per 180ms pause instead of per keystroke.
        // Empty query ("@" alone) also fetches, so the picker appears at once.
        // Invalidate results immediately on a new token so Enter/Tab during
        // the debounce cannot complete against stale matches.
        mentionResults = []
        mentionDebounce = Task { [weak store, weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled, let store, let self else { return }
            let results = await store.findFiles(query: token)
            guard !Task.isCancelled,
                  ChatView.mentionToken(in: store.draft) == token else { return }
            self.mentionResults = Array(results.prefix(8))
        }
    }

    func mentionMatches(draft: String) -> [FsEntry] {
        ChatView.mentionToken(in: draft) == nil ? [] : mentionResults
    }

    func commandMatches(draft: String, commands: [DevCommand]) -> [DevCommand] {
        guard let token = ChatView.commandPaletteToken(in: draft), !commands.isEmpty else { return [] }
        let marker = token.first == "$" ? "$" : "/"
        let typed = token.dropFirst().lowercased()
        if typed.isEmpty {
            return Array(commands.filter { marker == "$" ? $0.isSkill : !$0.isSkill }.prefix(8))
        }
        return Array(commands.filter { command in
            let matchesMarker = marker == "$" ? command.isSkill : !command.isSkill
            return matchesMarker && command.name.lowercased().contains(typed)
        }.prefix(8))
    }
}

/// Palette view reads `composer.draft` in its own body, so the parent body is
/// not invalidated on every keystroke.
struct ComposerPalette: View {
    @EnvironmentObject private var store: SessionStore
    @ObservedObject var composer: ComposerModel
    @ObservedObject var model: ComposerPaletteModel
    var onAttachMention: (FsEntry) -> Void
    var onApplyCompletion: (DevCommand) -> Void

    var body: some View {
        Group {
            if let token = ChatView.mentionToken(in: composer.draft) {
                FileMentionView(
                    results: model.mentionResults,
                    query: token,
                    selectedIndex: model.mentionIndex
                ) { entry in
                    onAttachMention(entry)
                }
            } else if !commands.isEmpty {
                CommandPaletteView(commands: commands, selectedIndex: model.paletteIndex) { command in
                    onApplyCompletion(command)
                }
            }
        }
        .onChange(of: composer.draft) { draft in
            model.draftChanged(draft, store: store)
        }
    }

    private var commands: [DevCommand] {
        model.commandMatches(draft: composer.draft, commands: store.commands)
    }
}

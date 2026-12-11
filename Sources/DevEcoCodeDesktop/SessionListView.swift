import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct SessionListView: View {
    @EnvironmentObject var store: SessionStore
    @Binding var section: AppSection

    @State private var query = ""
    @State private var renamingSession: Session?
    @State private var deletionCandidate: Session?
    @State private var hoveredSessionID: String?

    @AppStorage(AppSettings.Keys.sessionSort)
    private var sessionSortRaw = SessionSortOrder.recent.rawValue

    /// Memoizes the sidebar's derived lists. `body` re-evaluates on every
    /// `@Published` change — a streamed reply bumps several of them ~30×/s —
    /// and each evaluation used to re-filter `sessions` three times, re-sort
    /// every project group and scan the whole list once per pinned id.
    @State private var derivedCache = SidebarDerivedCache()

    private var sessionSort: SessionSortOrder {
        SessionSortOrder(rawValue: sessionSortRaw) ?? .recent
    }

    private var matches: (Session) -> Bool {
        guard !query.isEmpty else { return { _ in true } }
        return { session in
            session.displayTitle.localizedCaseInsensitiveContains(query)
                || (session.directory ?? "").localizedCaseInsensitiveContains(query)
        }
    }

    /// All lists the sidebar renders, computed once per (sessions, pins, sort,
    /// query) combination instead of once per body evaluation.
    private var derived: SidebarDerived {
        derivedCache.derived(
            sessions: store.sessions,
            revision: store.sessionsRevision,
            pinnedIDs: store.pinnedSessionIDs,
            sort: sessionSort,
            query: query,
            matches: matches
        )
    }

    private var activeSessions: [Session] { derived.active }
    private var archivedSessions: [Session] { derived.archived }
    private var projectGroups: [SessionProjectGroup] { derived.groups }
    private var pinnedSessions: [Session] { derived.pinned }

    var body: some View {
        VStack(spacing: 0) {
            // The sidebar owns the window's top-left corner: its row clears
            // the traffic lights and keeps the seamless Codex chrome.
            HStack(spacing: 8) {
                SectionSwitcher(selection: $section)
                Spacer(minLength: 4)
                ServerStatusDot()
            }
            .padding(.leading, 84)
            .padding(.trailing, 12)
            .frame(height: 46)

            HStack(spacing: 8) {
                Text(NSLocalizedString("Chats", comment: ""))
                    .font(.system(size: ChatTypography.sidebarTitle, weight: .semibold))
                Spacer()
                Menu {
                    ForEach(SessionSortOrder.allCases) { order in
                        Button {
                            sessionSortRaw = order.rawValue
                        } label: {
                            if sessionSort == order {
                                Label(order.label, systemImage: "checkmark")
                            } else {
                                Text(order.label)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(RoundedRectangle(cornerRadius: 7))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(Text(NSLocalizedString("Sort sessions", comment: "session sort")))
                .iconTooltip(NSLocalizedString("Sort sessions", comment: "session sort"))
                Button { store.createSession() } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(Theme.subtleFill, in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(NSLocalizedString("New session (⌘N)", comment: "")))
                .iconTooltip(NSLocalizedString("New session (⌘N)", comment: ""))
            }
            .padding(.horizontal, 14)
            .padding(.top, 2)
            .padding(.bottom, 9)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                            .font(.system(size: 13.5))
                    .foregroundStyle(.tertiary)
                TextField("Search sessions", text: $query)
                    .textFieldStyle(.plain)
                            .font(.system(size: ChatTypography.sidebarMeta))
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(NSLocalizedString("Clear search", comment: "")))
                    .iconTooltip(NSLocalizedString("Clear search", comment: ""))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Theme.chipFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 11)
            .padding(.bottom, 10)

            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 1)

            // Subagent sessions never render here, so a store containing only
            // internal children would otherwise show an empty list with no
            // explanation instead of the "no sessions" call to action.
            if activeSessions.isEmpty && archivedSessions.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "tray")
                        .foregroundStyle(.secondary)
                    Text(NSLocalizedString("No sessions yet", comment: ""))
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                    Text(NSLocalizedString("Create one with ⌘N", comment: ""))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                sessionList
            }

        }
        .background(Theme.sidebarFill)
        // NSSplitView-backed panes re-apply the window safe area; opt out so
        // this row sits flush with the titlebar like the rest of the chrome.
        .ignoresSafeArea(.container, edges: .top)
        .sheet(item: $renamingSession) { session in
            RenameSessionView(
                initialTitle: session.displayTitle,
                onCancel: { renamingSession = nil },
                onSave: { newTitle in
                    renamingSession = nil
                    Task { await store.rename(session, to: newTitle) }
                }
            )
        }
        .confirmationDialog(
            deletionCandidate.map {
                String(format: NSLocalizedString("Delete “%@”? The conversation will be removed from the server.", comment: ""), $0.displayTitle)
            } ?? "",
            isPresented: Binding(
                get: { deletionCandidate != nil },
                set: { if !$0 { deletionCandidate = nil } }
            ),
            titleVisibility: .visible,
            presenting: deletionCandidate
        ) { session in
            Button(NSLocalizedString("Delete", comment: ""), role: .destructive) {
                Task { await store.deleteSession(session) }
            }
            Button(NSLocalizedString("Cancel", comment: ""), role: .cancel) {}
        }
    }

    @ViewBuilder
    private var sessionList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2, pinnedViews: [.sectionHeaders]) {
                    if query.isEmpty {
                        if !pinnedSessions.isEmpty {
                            Section {
                                ForEach(pinnedSessions) { session in
                                    row(for: session)
                                }
                            } header: {
                                sectionHeader(NSLocalizedString("Pinned", comment: "session group"))
                            }
                        }
                        ForEach(projectGroups) { group in
                            Section {
                                ForEach(group.sessions) { session in
                                    row(for: session, showsDirectory: false)
                                }
                            } header: {
                                projectSectionHeader(group)
                            }
                        }
                        if !derived.archivedMatches.isEmpty {
                            Section {
                                ForEach(derived.archivedMatches) { session in
                                    row(for: session)
                                }
                            } header: {
                                sectionHeader(NSLocalizedString("Archived", comment: ""))
                            }
                        }
                    } else {
                        Section {
                            ForEach(derived.searchResults) { session in
                                row(for: session)
                            }
                            if derived.searchResults.isEmpty {
                                Text(String(format: NSLocalizedString("No sessions match “%@”", comment: ""), query))
                                    .font(.system(size: 12))
                                    .foregroundStyle(.tertiary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                            }
                        } header: {
                            sectionHeader(NSLocalizedString("Results", comment: ""))
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
            .onChange(of: store.selectedSessionID) { id in
                if let id {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
        }
    }

    private func projectSectionHeader(_ group: SessionProjectGroup) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "folder")
                .font(.system(size: 10))
            Text(group.name)
                .lineLimit(1)
            if !group.path.isEmpty {
                Text(String(format: NSLocalizedString("• %lld", comment: "session count"), group.sessions.count))
                    .foregroundStyle(.quaternary)
            }
            Spacer()
        }
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(.tertiary)
        .textCase(nil)
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .background(Theme.sidebarFill)
        .help(group.path)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: ChatTypography.sidebarSection, weight: .semibold))
            .foregroundStyle(.tertiary)
            .textCase(nil)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 4)
            .background(Theme.sidebarFill)
    }

    private func row(for session: Session, showsDirectory: Bool = true) -> some View {
        let selected = session.id == store.selectedSessionID
        let hovered = hoveredSessionID == session.id
        return Button {
            store.select(session.id)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        if store.pinnedSessionIDs.contains(session.id) {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Color.accentColor)
                        }
                        Text(session.displayTitle)
                            .font(.system(size: ChatTypography.body(14), weight: selected ? .semibold : .medium))
                            .foregroundStyle(.primary.opacity(selected ? 1 : 0.88))
                            .lineLimit(1)
                        if session.isSubagent {
                            Text(NSLocalizedString("subagent", comment: ""))
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.secondary.opacity(0.12), in: Capsule())
                        }
                        if session.isArchived {
                            Image(systemName: "archivebox")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                        if let indicator = store.indicator(for: session.id) {
                            SessionIndicatorBadge(indicator: indicator)
                        }
                        if store.changedFileCount(for: session.id) > 0 {
                            ChangedFilesBadge(count: store.changedFileCount(for: session.id))
                        }
                    }
                    if showsDirectory, let directory = session.directory {
                        Text((directory as NSString).lastPathComponent)
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                if let updated = session.updatedAt {
                    Text(updated, format: .relative(presentation: .named))
                            .font(.system(size: ChatTypography.sidebarMeta))
                            .foregroundStyle(.secondary.opacity(0.78))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .background(
                selected
                    ? Theme.refinedSelectedFill
                    : (hovered ? Theme.hoverFill : Color.clear),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            // Codex marks the active chat with a thin leading accent rule
            // instead of a filled pill; the row stays quiet at rest.
            .overlay(alignment: .leading) {
                if selected {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: 2, height: 14)
                        .padding(.leading, 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside {
                hoveredSessionID = session.id
            } else if hoveredSessionID == session.id {
                hoveredSessionID = nil
            }
        }
        .id(session.id)
        .contextMenu {
            Button(NSLocalizedString("Rename…", comment: "")) { renamingSession = session }
            Button(NSLocalizedString("Fork", comment: "")) {
                Task { await store.fork(session) }
            }
            Button(store.pinnedSessionIDs.contains(session.id)
                   ? NSLocalizedString("Unpin", comment: "")
                   : NSLocalizedString("Pin", comment: "")) {
                store.togglePinned(session.id)
            }
            Button(session.isArchived
                   ? NSLocalizedString("Unarchive", comment: "")
                   : NSLocalizedString("Archive", comment: "")) {
                Task { await store.setArchived(session, !session.isArchived) }
            }
            Divider()
            Button(NSLocalizedString("Export as Markdown…", comment: "")) {
                exportPanel(for: session)
            }
            Divider()
            Button(NSLocalizedString("Delete…", comment: ""), role: .destructive) { deletionCandidate = session }
        }
    }

    private func exportPanel(for session: Session) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = TranscriptExporter.suggestedFilename(for: session)
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.isExtensionHidden = false
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let destination = url.pathExtension.lowercased() == "md"
            ? url
            : url.deletingPathExtension().appendingPathExtension("md")
        Task {
            do {
                try await store.export(session, to: destination)
            } catch {
                store.errorMessage = String(
                    format: NSLocalizedString("Export failed: %@", comment: ""),
                    UserFacingError.message(error)
                )
            }
        }
    }
}

/// Compact sidebar cue for work that needs the user's attention. Priority is
/// decided by SessionStore.indicator(for:), so a permission prompt always
/// wins over a background spinner or an unread completion dot.
struct SessionIndicatorBadge: View {
    let indicator: SessionStore.SessionIndicator

    private var symbol: String {
        switch indicator.kind {
        case .permission: return "lock.shield.fill"
        case .question: return "questionmark.bubble.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .retry: return "exclamationmark.arrow.circlepath"
        case .busy: return "circle.dotted"
        case .unread: return "circle.fill"
        }
    }

    private var tint: Color {
        switch indicator.kind {
        case .permission, .retry: return .orange
        case .question: return .blue
        case .failed: return .red
        case .busy: return .secondary
        case .unread: return .accentColor
        }
    }

    private var help: String {
        switch indicator.kind {
        case .permission: return NSLocalizedString("Needs permission", comment: "")
        case .question: return NSLocalizedString("Needs an answer", comment: "")
        case .failed: return NSLocalizedString("Session failed", comment: "")
        case .retry: return NSLocalizedString("Retrying", comment: "")
        case .busy: return NSLocalizedString("Generating", comment: "")
        case .unread: return NSLocalizedString("New activity", comment: "")
        }
    }

    var body: some View {
        Group {
            if indicator.kind == .busy {
                ProgressView()
                    .controlSize(.mini)
            } else if indicator.kind == .unread {
                Circle()
                    .fill(tint)
                    .frame(width: 7, height: 7)
            } else {
                HStack(spacing: 2) {
                    Image(systemName: symbol)
                        .font(.caption2)
                    if indicator.count > 1 {
                        Text("\(indicator.count)")
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                    }
                }
                .foregroundStyle(tint)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(tint.opacity(0.12), in: Capsule())
            }
        }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Sidebar cue for a session that changed files this run. Shown even for
/// background sessions, whose changes the Review panel cannot surface until
/// the conversation is selected.
struct ChangedFilesBadge: View {
    let count: Int

    private var help: String {
        NSLocalizedString("Files changed in this session", comment: "sidebar changed-file badge tooltip")
    }

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "doc.badge.ellipsis")
                .font(.caption2)
            Text("\(count)")
                .font(.caption2.weight(.semibold))
                .monospacedDigit()
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
        .padding(.vertical, 1)
        .background(Color.secondary.opacity(0.12), in: Capsule())
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct RenameSessionView: View {
    let initialTitle: String
    let onCancel: () -> Void
    let onSave: (String) -> Void

    @State private var title: String
    @FocusState private var titleFocused: Bool

    init(initialTitle: String, onCancel: @escaping () -> Void, onSave: @escaping (String) -> Void) {
        self.initialTitle = initialTitle
        self.onCancel = onCancel
        self.onSave = onSave
        let isUntitled = initialTitle == NSLocalizedString("Untitled session", comment: "")
            || initialTitle == NSLocalizedString("New session", comment: "")
        _title = State(initialValue: isUntitled ? "" : initialTitle)
    }

    var body: some View {
        VStack(spacing: 14) {
            Text(NSLocalizedString("Rename Session", comment: ""))
                .font(.headline)
            TextField("Session title", text: $title)
                .textFieldStyle(.roundedBorder)
                .focused($titleFocused)
                .onSubmit { commit() }
            HStack {
                Spacer()
                Button(NSLocalizedString("Cancel", comment: ""), action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(NSLocalizedString("Save", comment: ""), action: commit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 360)
        .onAppear { titleFocused = true }
    }

    private func commit() {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onSave(trimmed)
    }
}

/// Every list the sidebar renders, derived from one pass over `sessions`.
struct SidebarDerived {
    var active: [Session] = []
    var archived: [Session] = []
    var pinned: [Session] = []
    var groups: [SessionProjectGroup] = []
    var archivedMatches: [Session] = []
    var searchResults: [Session] = []
}

/// Memoizes `SidebarDerived`. SwiftUI re-evaluates the sidebar body on every
/// `@Published` mutation in the store — a streaming reply bumps `messages`,
/// `activeSessionIDs` and `transcriptRevision` many times a second — and the
/// derived lists only change when the session list, the pins, the sort order
/// or the search query do. Keyed on exactly those inputs, so streaming churn
/// costs a comparison instead of three filters, a sort and a regroup.
final class SidebarDerivedCache {
    private var cached = SidebarDerived()
    private var cachedRevision = Int.min
    private var cachedPins: [String] = []
    private var cachedSort: SessionSortOrder?
    private var cachedQuery = ""
    private var hasValue = false

    func derived(
        sessions: [Session],
        revision: Int,
        pinnedIDs: [String],
        sort: SessionSortOrder,
        query: String,
        matches: (Session) -> Bool
    ) -> SidebarDerived {
        if hasValue,
           revision == cachedRevision,
           pinnedIDs == cachedPins,
           sort == cachedSort,
           query == cachedQuery {
            return cached
        }

        var result = SidebarDerived()
        // One pass instead of three filters over the same array.
        for session in sessions where !session.isSubagent {
            if session.isArchived {
                result.archived.append(session)
            } else {
                result.active.append(session)
            }
        }

        let pinnedSet = Set(pinnedIDs)
        let unpinned = result.active.filter { !pinnedSet.contains($0.id) }
        result.groups = SessionProjectGroup.groups(unpinned, sort: sort)

        // Pin order first (newest pin first), then anything pinned that fell
        // out of the stored list keeps its recency position.
        var activeByID: [String: Session] = [:]
        activeByID.reserveCapacity(result.active.count)
        for session in result.active { activeByID[session.id] = session }
        result.pinned = pinnedIDs.compactMap { activeByID[$0] }

        // The archived section renders in both modes: unfiltered while the
        // query is empty, narrowed to the hits while it is not.
        result.archivedMatches = query.isEmpty ? result.archived : result.archived.filter(matches)
        if !query.isEmpty {
            var all = result.active
            all.append(contentsOf: result.archived)
            result.searchResults = all.filter(matches).sorted(by: sort.areInIncreasingOrder)
        }

        cached = result
        cachedRevision = revision
        cachedPins = pinnedIDs
        cachedSort = sort
        cachedQuery = query
        hasValue = true
        return result
    }
}

/// Pure grouping helper so project sections can be unit-tested without SwiftUI.
struct SessionProjectGroup: Identifiable {
    let id: String
    let name: String
    let path: String
    var sessions: [Session]

    static func groups(_ sessions: [Session], sort: SessionSortOrder = .recent) -> [SessionProjectGroup] {
        var groups: [String: SessionProjectGroup] = [:]
        for session in sessions {
            let path = session.directory ?? ""
            let name = path.isEmpty
                ? NSLocalizedString("No project", comment: "session group")
                : (path as NSString).lastPathComponent
            var group = groups[path] ?? SessionProjectGroup(id: path, name: name, path: path, sessions: [])
            group.sessions.append(session)
            groups[path] = group
        }
        return groups.values
            .map { group in
                var copy = group
                copy.sessions.sort(by: sort.areInIncreasingOrder)
                return copy
            }
            .sorted { lhs, rhs in
                switch sort {
                case .recent:
                    let lhsUpdated = lhs.sessions.first?.updatedAt ?? .distantPast
                    let rhsUpdated = rhs.sessions.first?.updatedAt ?? .distantPast
                    if lhsUpdated == rhsUpdated { return lhs.name < rhs.name }
                    return lhsUpdated > rhsUpdated
                case .title:
                    return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                }
            }
    }
}

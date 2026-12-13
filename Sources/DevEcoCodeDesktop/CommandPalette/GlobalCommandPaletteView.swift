import SwiftUI
import AppKit

/// ⌘K command palette. Results are assembled locally from existing store and
/// server state; no new service calls or protocols are required.
@MainActor
struct GlobalCommandPaletteView: View {
    @EnvironmentObject var store: SessionStore
    @EnvironmentObject var server: ServerManager
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var selectedIndex = 0
    @FocusState private var fieldFocused: Bool

    /// Flat result order matching the visible sections: commands, sessions,
    /// projects. Used by arrow-key / Tab navigation and Enter.
    private enum PaletteRow: Hashable {
        case command(Int)
        /// The index, not the session ID: two rows can legitimately share an
        /// id (same title/updated time) but they are still separate targets.
        case session(Int)
        case project(Int)
    }

    private var rows: [PaletteRow] {
        var result: [PaletteRow] = []
        result += filteredCommands.indices.map(PaletteRow.command)
        result += filteredSessions.indices.map(PaletteRow.session)
        result += recentProjects.indices.map(PaletteRow.project)
        return result
    }

    private func moveSelection(_ delta: Int) {
        guard !rows.isEmpty else { return }
        selectedIndex = (selectedIndex + delta + rows.count) % rows.count
    }

    private func runSelected() {
        guard rows.indices.contains(selectedIndex) else { return }
        switch rows[selectedIndex] {
        case .command(let index): run(filteredCommands[index])
        case .session(let index): commitSession(filteredSessions[index].id)
        case .project(let index): commitProject(recentProjects[index].path)
        }
    }

    private func isSelected(_ row: PaletteRow) -> Bool {
        selectedIndex == rowIndex(row)
    }

    private func rowIndex(_ row: PaletteRow) -> Int? {
        rows.firstIndex(of: row)
    }

    private let commands: [CommandAction]

    init() {
        self.commands = CommandAction.defaults
    }

    init(commands: [CommandAction]) {
        self.commands = commands
    }

    private var needle: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var filteredCommands: [CommandAction] {
        guard !needle.isEmpty else { return commands }
        return commands.filter {
            Self.localizedTitles(for: $0).contains { $0.localizedCaseInsensitiveContains(needle) }
                || $0.keywords.contains { $0.localizedCaseInsensitiveContains(needle) }
        }
    }

    var filteredSessions: [Session] {
        Self.filteredSessions(store.sessions, query: query)
    }

    var recentProjects: [URL] {
        Self.filteredProjects(server.recentProjects, query: query)
    }

    static func filteredSessions(_ sessions: [Session], query: String) -> [Session] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = sessions.filter { !$0.isSubagent }
        let matched = needle.isEmpty
            ? visible
            : visible.filter {
                $0.displayTitle.localizedCaseInsensitiveContains(needle)
                    || ($0.directory ?? "").localizedCaseInsensitiveContains(needle)
            }
        return matched.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
    }

    static func filteredProjects(_ projects: [URL], query: String) -> [URL] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return projects }
        return projects.filter { $0.path.localizedCaseInsensitiveContains(needle) }
    }

    private static func localizedTitles(for command: CommandAction) -> [String] {
        return [
            command.title,
            command.subtitle,
            NSLocalizedString(command.localizationKey, comment: ""),
            NSLocalizedString(command.subtitleLocalizationKey, comment: ""),
        ]
    }

    private var hasResults: Bool {
        !filteredCommands.isEmpty || !filteredSessions.isEmpty || !recentProjects.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search sessions, projects, and commands…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($fieldFocused)
                    .onChange(of: query) { _ in selectedIndex = 0 }
                    .onSubmit { runSelected() }
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(16)

            Divider()

            if !hasResults {
                VStack {
                    Text(NSLocalizedString("No matching results", comment: ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    if !filteredCommands.isEmpty {
                        Section(NSLocalizedString("Commands", comment: "")) {
                            ForEach(Array(filteredCommands.enumerated()), id: \.element.id) { offset, command in
                                Button { selectedIndex = offset; run(command) } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: command.symbol)
                                            .foregroundStyle(.secondary)
                                            .frame(width: 20)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(command.title)
                                                .font(.system(size: 13, weight: .medium))
                                            if !command.subtitle.isEmpty {
                                                Text(command.subtitle)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                        Text(command.shortcut)
                                            .font(.caption)
                                            .foregroundStyle(.tertiary)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .listRowBackground(
                                    isSelected(.command(offset)) ? Theme.hoverFill : Color.clear
                                )
                            }
                        }
                    }

                    if !filteredSessions.isEmpty {
                        Section(NSLocalizedString("Sessions", comment: "")) {
                            ForEach(Array(filteredSessions.enumerated()), id: \.offset) { offset, session in
                                Button { selectedIndex = offset + filteredCommands.count; commit(session) } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "bubble.left")
                                            .foregroundStyle(.secondary)
                                            .frame(width: 20)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(session.displayTitle)
                                                .font(.system(size: 13, weight: .medium))
                                            if let directory = session.directory {
                                                Text(directory)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                                    .truncationMode(.middle)
                                            }
                                        }
                                        Spacer()
                                        if let indicator = store.indicator(for: session.id) {
                                            SessionIndicatorBadge(indicator: indicator)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .listRowBackground(
                                    isSelected(.session(offset)) ? Theme.hoverFill : Color.clear
                                )
                            }
                        }
                    }

                    if !recentProjects.isEmpty {
                        Section(NSLocalizedString("Projects", comment: "")) {
                            ForEach(Array(recentProjects.enumerated()), id: \.offset) { offset, project in
                                Button {
                                    selectedIndex = offset + filteredCommands.count + filteredSessions.count
                                    commit(project)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "folder")
                                            .foregroundStyle(.secondary)
                                            .frame(width: 20)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(project.lastPathComponent)
                                                .font(.system(size: 13, weight: .medium))
                                            Text(project.path)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .listRowBackground(
                                    isSelected(.project(offset)) ? Theme.hoverFill : Color.clear
                                )
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .frame(width: 560, height: 460)
        .background(Theme.chromeFill)
        .onAppear {
            fieldFocused = true
            installKeyMonitor()
        }
        .onDisappear {
            removeKeyMonitor()
        }
    }

    @State private var keyMonitor: Any?

    /// macOS 12 has no SwiftUI `onKeyPress`; a local NSEvent monitor covers
    /// ↑/↓/Tab while the palette owns the key window.
    private func installKeyMonitor() {
        // Replacing the token without unregistering leaks the previous
        // monitor, which keeps consuming arrows/Tab after the palette closes.
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard fieldFocused else { return event }
            switch event.keyCode {
            case 125: // down arrow
                moveSelection(1)
                return nil
            case 126: // up arrow
                moveSelection(-1)
                return nil
            case 48: // tab
                moveSelection(event.modifierFlags.contains(.shift) ? -1 : 1)
                return nil
            default:
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
    }

    private func run(_ command: CommandAction) {
        dismiss()
        command.run(store, server)
    }

    private func commit(_ session: Session) {
        commitSession(session.id)
    }

    private func commitSession(_ sessionID: String) {
        store.select(sessionID)
        dismiss()
    }

    private func commit(_ project: URL) {
        commitProject(project.path)
    }

    private func commitProject(_ path: String) {
        server.openProject(URL(fileURLWithPath: path))
        dismiss()
    }
}

@MainActor
struct CommandAction: Identifiable {
    let id = UUID()
    let title: String
    let subtitle: String
    let localizationKey: String
    let subtitleLocalizationKey: String
    let symbol: String
    let shortcut: String
    let keywords: [String]
    let run: (SessionStore, ServerManager) -> Void

    static let defaults: [CommandAction] = [
        CommandAction(
            title: NSLocalizedString("New Session", comment: ""),
            subtitle: NSLocalizedString("Start a new conversation in the current project", comment: ""),
            localizationKey: "New Session",
            subtitleLocalizationKey: "Start a new conversation in the current project",
            symbol: "square.and.pencil",
            shortcut: "⌘N",
            keywords: ["new", "create", "session", "chat"],
            run: { store, _ in store.createSession() }
        ),
        CommandAction(
            title: NSLocalizedString("Next Unread Session", comment: ""),
            subtitle: NSLocalizedString("Jump to the newest conversation with unread output", comment: ""),
            localizationKey: "Next Unread Session",
            subtitleLocalizationKey: "Jump to the newest conversation with unread output",
            symbol: "envelope.badge",
            shortcut: "⌥⌘U",
            keywords: ["unread", "next", "notify", "inbox"],
            run: { store, _ in store.selectNextUnreadSession() }
        ),
        CommandAction(
            title: NSLocalizedString("Choose Project Folder…", comment: ""),
            subtitle: NSLocalizedString("Switch the running server to another project", comment: ""),
            localizationKey: "Choose Project Folder…",
            subtitleLocalizationKey: "Switch the running server to another project",
            symbol: "folder",
            shortcut: "",
            keywords: ["project", "folder", "open", "workspace"],
            run: { _, server in server.chooseFolder() }
        ),
        CommandAction(
            title: NSLocalizedString("Review File Changes", comment: ""),
            subtitle: NSLocalizedString("Open the docked review panel", comment: ""),
            localizationKey: "Review File Changes",
            subtitleLocalizationKey: "Open the docked review panel",
            symbol: "doc.text.magnifyingglass",
            shortcut: "⌘J",
            keywords: ["review", "diff", "files", "changes", "work panel"],
            run: { _, _ in
                NotificationCenter.postToKeyWindow(.openWorkPanel)
            }
        ),
        CommandAction(
            title: NSLocalizedString("Export Session…", comment: ""),
            subtitle: NSLocalizedString("Export the selected transcript as Markdown", comment: ""),
            localizationKey: "Export Session…",
            subtitleLocalizationKey: "Export the selected transcript as Markdown",
            symbol: "square.and.arrow.up",
            shortcut: "",
            keywords: ["export", "markdown", "session", "transcript"],
            run: { _, _ in
                NotificationCenter.postToKeyWindow(.exportSelectedSession)
            }
        ),
        CommandAction(
            title: NSLocalizedString("Start Server", comment: ""),
            subtitle: NSLocalizedString("Start the local deveco serve process", comment: ""),
            localizationKey: "Start Server",
            subtitleLocalizationKey: "Start the local deveco serve process",
            symbol: "play.circle",
            shortcut: "",
            keywords: ["server", "start", "serve"],
            run: { _, server in
                if server.state != .running { server.start() }
            }
        ),
        CommandAction(
            title: NSLocalizedString("Stop Server", comment: ""),
            subtitle: NSLocalizedString("Stop the local deveco serve process", comment: ""),
            localizationKey: "Stop Server",
            subtitleLocalizationKey: "Stop the local deveco serve process",
            symbol: "stop.circle",
            shortcut: "",
            keywords: ["server", "stop", "serve"],
            run: { _, server in
                if server.state == .running { server.stop() }
            }
        ),
        CommandAction(
            title: NSLocalizedString("Settings…", comment: ""),
            subtitle: NSLocalizedString("Open application settings", comment: ""),
            localizationKey: "Settings…",
            subtitleLocalizationKey: "Open application settings",
            symbol: "gearshape",
            shortcut: "⌘,",
            keywords: ["settings", "preferences", "providers", "permissions"],
            run: { _, _ in
                ContentView.openSettings()
            }
        ),
        CommandAction(
            title: NSLocalizedString("Agents & Tools Settings", comment: ""),
            subtitle: NSLocalizedString("Inspect skills, agents, MCP servers, and capabilities", comment: ""),
            localizationKey: "Agents & Tools Settings",
            subtitleLocalizationKey: "Inspect skills, agents, MCP servers, and capabilities",
            symbol: "wrench.and.screwdriver",
            shortcut: "",
            keywords: ["mcp", "skill", "agent", "tools", "settings"],
            run: { _, _ in ContentView.openSettings(pane: .tools) }
        ),
        CommandAction(
            title: NSLocalizedString("Permissions Settings", comment: ""),
            subtitle: NSLocalizedString("Review saved allow and deny rules", comment: ""),
            localizationKey: "Permissions Settings",
            subtitleLocalizationKey: "Review saved allow and deny rules",
            symbol: "lock.shield",
            shortcut: "",
            keywords: ["permission", "approval", "allow", "deny", "settings"],
            run: { _, _ in ContentView.openSettings(pane: .permissions) }
        ),
        CommandAction(
            title: NSLocalizedString("Models & Providers Settings", comment: ""),
            subtitle: NSLocalizedString("Configure models, providers, and Huawei sign-in", comment: ""),
            localizationKey: "Models & Providers Settings",
            subtitleLocalizationKey: "Configure models, providers, and Huawei sign-in",
            symbol: "sparkles.rectangle.stack",
            shortcut: "",
            keywords: ["model", "provider", "huawei", "sign in", "settings"],
            run: { _, _ in ContentView.openModelsSettings() }
        ),
    ]
}

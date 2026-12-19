import SwiftUI
import AppKit
import UniformTypeIdentifiers
import UserNotifications

enum SettingsPane: String, CaseIterable, Identifiable {
    case general, models, server, chat, shortcuts, permissions, tools, usage, about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return NSLocalizedString("General", comment: "")
        case .models: return NSLocalizedString("Models & Providers", comment: "")
        case .server: return NSLocalizedString("Server", comment: "")
        case .chat: return NSLocalizedString("Chat", comment: "")
        case .shortcuts: return NSLocalizedString("Shortcuts", comment: "")
        case .permissions: return NSLocalizedString("Permissions", comment: "")
        case .tools: return NSLocalizedString("Agents & Tools", comment: "")
        case .usage: return NSLocalizedString("Usage", comment: "")
        case .about: return NSLocalizedString("About", comment: "")
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .models: return "sparkles.rectangle.stack"
        case .server: return "server.rack"
        case .chat: return "bubble.left.and.bubble.right"
        case .shortcuts: return "keyboard"
        case .permissions: return "lock.shield"
        case .tools: return "wrench.and.screwdriver"
        case .usage: return "chart.bar"
        case .about: return "info.circle"
        }
    }
}

enum SettingsNavigation {
    static let requestedPaneKey = "com.deveco.settings.requestedPane"

    static func requestPane(_ pane: SettingsPane) {
        UserDefaults.standard.set(pane.rawValue, forKey: requestedPaneKey)
    }

    static func consumeRequestedPane() -> SettingsPane? {
        guard let raw = UserDefaults.standard.string(forKey: requestedPaneKey),
              let pane = SettingsPane(rawValue: raw) else { return nil }
        UserDefaults.standard.removeObject(forKey: requestedPaneKey)
        return pane
    }
}

struct SettingsView: View {
    @State private var selection: SettingsPane

    init() {
        _selection = State(initialValue: SettingsNavigation.consumeRequestedPane() ?? .general)
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Label(NSLocalizedString("Settings", comment: ""), systemImage: "gearshape.2")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.top, 18)
                    .padding(.bottom, 8)

                ForEach(SettingsPane.allCases) { pane in
                    Button {
                        selection = pane
                    } label: {
                        HStack(spacing: 9) {
                            Image(systemName: pane.symbol)
                                .font(.system(size: 13, weight: .medium))
                                .frame(width: 18)
                            Text(pane.title)
                                .font(.system(size: 12.5, weight: selection == pane ? .semibold : .regular))
                                .fixedSize(horizontal: true, vertical: false)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(selection == pane ? Theme.refinedSelectedFill : Color.clear)
                        )
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(selection == pane ? Color.primary : Color.secondary)
                }
                Spacer(minLength: 0)
            }
            .frame(width: 184)
            .padding(.bottom, 14)
            .background(Theme.sidebarFill)

            Divider()

            Group {
                switch selection {
                case .general: GeneralSettingsPane()
                case .models: ProvidersView()
                case .server: ServerSettingsPane()
                case .chat: ChatSettingsPane()
                case .shortcuts: ShortcutsSettingsPane()
                case .permissions: PermissionsSettingsPane()
                case .tools: ToolsSettingsPane()
                case .usage: UsageSettingsPane()
                case .about: AboutSettingsPane()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(
            minWidth: 1120,
            idealWidth: 1120,
            maxWidth: .infinity,
            minHeight: 820,
            idealHeight: 820,
            maxHeight: .infinity
        )
        .background(Theme.canvas)
        .onReceive(NotificationCenter.default.publisher(for: .openModelsSettings)) { _ in
            selection = .models
        }
    }
}

private struct SettingsSection<Content: View>: View {
    let title: String
    let subtitle: String?
    let content: Content

    init(
        title: String,
        subtitle: String? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.refinedCardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Theme.refinedCardStroke)
        )
    }
}

// MARK: - Keyboard shortcuts

private struct ShortcutsSettingsPane: View {
    private struct Shortcut: Identifiable {
        let id = UUID()
        let title: String
        let keys: String
    }

    private struct ShortcutGroup: Identifiable {
        let id: String
        let shortcuts: [Shortcut]
    }

    private var groups: [ShortcutGroup] {
        [
            ShortcutGroup(id: NSLocalizedString("General", comment: ""), shortcuts: [
                Shortcut(title: NSLocalizedString("New Session", comment: ""), keys: "⌘N"),
                Shortcut(title: NSLocalizedString("Command Palette…", comment: ""), keys: "⌘⇧P"),
                Shortcut(title: NSLocalizedString("Quick Switch…", comment: ""), keys: "⌘K"),
                Shortcut(title: NSLocalizedString("Settings", comment: ""), keys: "⌘,"),
                Shortcut(title: NSLocalizedString("Toggle Sidebar", comment: ""), keys: "⌘B"),
            ]),
            ShortcutGroup(id: NSLocalizedString("Conversation", comment: ""), shortcuts: [
                Shortcut(title: NSLocalizedString("Send message", comment: ""), keys: "⏎ / ⌘⏎"),
                Shortcut(title: NSLocalizedString("New line", comment: ""), keys: "⇧⏎"),
                Shortcut(title: NSLocalizedString("Stop Generating", comment: ""), keys: "⌘."),
                Shortcut(title: NSLocalizedString("Find in Conversation", comment: ""), keys: "⌘F"),
                Shortcut(title: NSLocalizedString("Scroll to Top", comment: ""), keys: "⌘↑"),
                Shortcut(title: NSLocalizedString("Scroll to Bottom", comment: ""), keys: "⌘↓"),
                Shortcut(title: NSLocalizedString("Previous prompt", comment: ""), keys: "⌥↑"),
                Shortcut(title: NSLocalizedString("Next prompt", comment: ""), keys: "⌥↓"),
                Shortcut(title: NSLocalizedString("Close overlay", comment: ""), keys: "Esc"),
            ]),
            ShortcutGroup(id: NSLocalizedString("Navigation", comment: ""), shortcuts: [
                Shortcut(title: NSLocalizedString("Next Unread Session", comment: ""), keys: "⌥⌘U"),
                Shortcut(title: NSLocalizedString("Review File Changes", comment: ""), keys: "⌘J"),
            ]),
        ]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(groups) { group in
                    SettingsSection(title: group.id) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(group.shortcuts) { shortcut in
                                HStack {
                                    Text(shortcut.title)
                                        .font(.system(size: 13))
                                    Spacer()
                                    Text(shortcut.keys)
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(Theme.chipFill, in: RoundedRectangle(cornerRadius: 5))
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.top, 18)
            .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.canvas)
    }
}

// MARK: - Agents & Tools

private struct ToolsSettingsPane: View {
    @EnvironmentObject var tooling: ToolingStore
    @EnvironmentObject var server: ServerManager
    @State private var mcpSearch = ""
    @State private var expandedMCP: String?
    @State private var skillSearch = ""

    private var filteredSkills: [SkillInfo] {
        let query = skillSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return tooling.skills }
        return tooling.skills.filter { skill in
            skill.name.localizedCaseInsensitiveContains(query)
                || (skill.description ?? "").localizedCaseInsensitiveContains(query)
                || skill.location.localizedCaseInsensitiveContains(query)
                || skill.content.localizedCaseInsensitiveContains(query)
        }
    }

    private var recentSkills: [SkillInfo] {
        let skillsByName = Dictionary(tooling.skills.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        return AppSettings.recentSkills.compactMap { skillsByName[$0] }
    }

    private func insertSkill(_ skill: SkillInfo) {
        NotificationCenter.default.post(name: .insertSkill, object: skill.name)
        NotificationCenter.postToKeyWindow(.insertSkill)
    }

    private var filteredMCPNames: [String] {
        let names = tooling.mcpStatus.keys.sorted()
        let query = mcpSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return names }
        return names.filter { name in
            let status = tooling.mcpStatus[name] ?? .unknown("")
            return name.localizedCaseInsensitiveContains(query)
                || status.localizedLabel.localizedCaseInsensitiveContains(query)
                || (status.detail ?? "").localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SettingsSection(
                    title: NSLocalizedString("Agents & Tools", comment: ""),
                    subtitle: NSLocalizedString("Skills, agents and MCP servers discovered from the local deveco CLI.", comment: "")
                ) {
                    HStack {
                        if tooling.isLoading {
                            ProgressView().controlSize(.small)
                            Text(NSLocalizedString("Loading tools…", comment: ""))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(NSLocalizedString("Refresh", comment: "")) {
                            Task { await tooling.load() }
                        }
                        .controlSize(.small)
                        .disabled(tooling.isLoading)
                    }
                    if let error = tooling.errorMessage {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                }

                SettingsSection(title: NSLocalizedString("Skills", comment: "")) {
                    if tooling.skills.isEmpty {
                        emptyText(NSLocalizedString("No skills available.", comment: ""))
                    } else {
                        TextField(NSLocalizedString("Search skills", comment: ""), text: $skillSearch)
                            .textFieldStyle(.roundedBorder)
                        if !recentSkills.isEmpty && skillSearch.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(NSLocalizedString("Recently used", comment: ""))
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                HStack(spacing: 6) {
                                    ForEach(recentSkills.prefix(6)) { skill in
                                        Button {
                                            insertSkill(skill)
                                        } label: {
                                            Text("$" + skill.name)
                                                .font(.system(size: 11, design: .monospaced))
                                        }
                                        .controlSize(.small)
                                        .help(NSLocalizedString("Insert into the composer", comment: ""))
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if filteredSkills.isEmpty {
                            emptyText(NSLocalizedString("No matching skills.", comment: ""))
                        }
                        ForEach(filteredSkills) { skill in
                            DisclosureGroup {
                                Text(skill.content)
                                    .font(.system(size: 11, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(skill.name)
                                            .font(.system(size: 13, weight: .medium))
                                        if skill.slash == true {
                                            Text("/")
                                                .font(.caption)
                                                .foregroundStyle(.blue)
                                        }
                                        Spacer()
                                        Button(NSLocalizedString("Insert", comment: "")) { insertSkill(skill) }
                                        .controlSize(.small)
                                    }
                                    Text(skill.description ?? skill.location)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                        }
                    }
                }

                SettingsSection(title: NSLocalizedString("Agents", comment: "")) {
                    if tooling.agents.isEmpty {
                        emptyText(NSLocalizedString("No agents available.", comment: ""))
                    } else {
                        ForEach(tooling.agents) { agent in
                            DisclosureGroup {
                                if let system = agent.system, !system.isEmpty {
                                    Text(system)
                                        .font(.system(size: 11, design: .monospaced))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                } else {
                                    emptyText(NSLocalizedString("No system prompt reported.", comment: ""))
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(agent.id)
                                            .font(.system(size: 13, weight: .medium))
                                        if agent.hidden == true {
                                            Text(NSLocalizedString("Hidden", comment: ""))
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Text(agent.model.map { "\($0.providerID)/\($0.id)" } ?? agent.mode ?? "")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if let description = agent.description, !description.isEmpty {
                                        Text(description)
                                            .font(.caption)
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(2)
                                    }
                                }
                            }
                        }
                    }
                }

                SettingsSection(title: "MCP") {
                    if tooling.mcpStatus.isEmpty {
                        emptyText(NSLocalizedString("No MCP servers configured.", comment: ""))
                    } else {
                        TextField(NSLocalizedString("Search MCP servers", comment: ""), text: $mcpSearch)
                            .textFieldStyle(.roundedBorder)
                        if filteredMCPNames.isEmpty {
                            emptyText(NSLocalizedString("No matching MCP servers.", comment: ""))
                        }
                        ForEach(filteredMCPNames, id: \.self) { name in
                            let status = tooling.mcpStatus[name] ?? .unknown("")
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Circle()
                                        .fill(status.statusColor)
                                        .frame(width: 7, height: 7)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(name)
                                            .font(.system(size: 13, weight: .medium))
                                        Text(status.localizedLabel)
                                            .font(.caption)
                                            .foregroundStyle(status.statusColor)
                                    }
                                    Spacer()
                                    if let detail = status.detail, !detail.isEmpty {
                                        Button {
                                            withAnimation(.easeOut(duration: 0.15)) {
                                                expandedMCP = expandedMCP == name ? nil : name
                                            }
                                        } label: {
                                            Image(systemName: expandedMCP == name ? "chevron.up" : "chevron.down")
                                                .font(.system(size: 10, weight: .semibold))
                                        }
                                        .buttonStyle(.plain)
                                        .help(NSLocalizedString("Show MCP details", comment: ""))
                                    }
                                    if status.canDisconnect {
                                        Button(NSLocalizedString("Disconnect", comment: "")) {
                                            Task { await tooling.disconnectMCP(name) }
                                        }
                                        .controlSize(.small)
                                    } else if status.canConnect {
                                        Button(NSLocalizedString("Connect", comment: "")) {
                                            Task { await tooling.connectMCP(name) }
                                        }
                                        .controlSize(.small)
                                    }
                                }
                                if expandedMCP == name, let detail = status.detail, !detail.isEmpty {
                                    HStack(alignment: .top, spacing: 8) {
                                        Text(detail)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        Button(NSLocalizedString("Copy", comment: "")) {
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(detail, forType: .string)
                                        }
                                        .controlSize(.small)
                                    }
                                    .padding(8)
                                    .background(Theme.subtleFill, in: RoundedRectangle(cornerRadius: 6))
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }

                SettingsSection(title: NSLocalizedString("Capabilities", comment: "")) {
                    infoRow(
                        label: NSLocalizedString("Server version", comment: ""),
                        value: server.serverVersion ?? NSLocalizedString("Unknown", comment: "")
                    )
                    infoRow(
                        label: NSLocalizedString("Background subagents", comment: ""),
                        value: tooling.capabilities.backgroundSubagents == true
                            ? NSLocalizedString("Supported", comment: "")
                            : NSLocalizedString("Not reported", comment: "")
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.top, 18)
            .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.canvas)
        .task { await tooling.load() }
    }

    private func emptyText(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.tertiary)
    }

    private func infoRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 13))
            Spacer()
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - General

private struct GeneralSettingsPane: View {
    @AppStorage(AppSettings.Keys.quitBehavior)
    private var quitBehaviorRaw = QuitBehavior.stopServer.rawValue
    @AppStorage(AppSettings.Keys.appLanguage)
    private var appLanguageRaw = "zh-Hans"
    @AppStorage(AppSettings.Keys.appAppearance)
    private var appAppearanceRaw = AppAppearance.dark.rawValue
    @AppStorage(AppSettings.Keys.appIconStyle)
    private var appIconStyleRaw = AppIconStyle.indigo.rawValue

    @State private var launchAtLogin = LoginItemManager.isEnabled
    @State private var launchError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SettingsSection(
                    title: NSLocalizedString("Appearance", comment: ""),
                    subtitle: NSLocalizedString("Takes effect after relaunch.", comment: "")
                ) {
                    HStack(spacing: 12) {
                        Text(NSLocalizedString("Theme", comment: ""))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 56, alignment: .leading)
                        Picker("", selection: $appAppearanceRaw) {
                            ForEach(AppAppearance.allCases) { appearance in
                                Text(appearance.label).tag(appearance.rawValue)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 300)
                        .onChange(of: appAppearanceRaw) { _ in
                            AppSettings.applyAppearanceOverride()
                        }
                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 12) {
                        Text(NSLocalizedString("Language", comment: ""))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 56, alignment: .leading)
                        Picker("", selection: $appLanguageRaw) {
                            Text(NSLocalizedString("Follow system", comment: "")).tag("system")
                            Text("简体中文").tag("zh-Hans")
                            Text("English").tag("en")
                        }
                        .labelsHidden()
                        .frame(width: 300)
                        Spacer(minLength: 0)
                    }
                    .onChange(of: appLanguageRaw) { _ in AppSettings.applyLanguageOverride() }
                }

                SettingsSection(
                    title: NSLocalizedString("App Icon", comment: ""),
                    subtitle: NSLocalizedString("Choose the icon shown in the Dock and Finder.", comment: "")
                ) {
                    iconPicker
                }

                SettingsSection(
                    title: NSLocalizedString("Startup & Quit", comment: ""),
                    subtitle: NSLocalizedString("Control how the app and local server behave.", comment: "")
                ) {
                    HStack(spacing: 12) {
                        Text(NSLocalizedString("When app quits:", comment: ""))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 92, alignment: .leading)
                        Picker("", selection: $quitBehaviorRaw) {
                            Text(NSLocalizedString("Stop server", comment: "")).tag(QuitBehavior.stopServer.rawValue)
                            Text(NSLocalizedString("Keep server running", comment: "")).tag(QuitBehavior.keepRunning.rawValue)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 360)
                        Spacer(minLength: 0)
                    }
                    Text(NSLocalizedString("Keeping the server running lets the next launch skip the boot wait, but the deveco process stays alive in the background.", comment: ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if LoginItemManager.isSupported {
                        Divider()
                        Toggle(NSLocalizedString("Launch at login", comment: ""), isOn: $launchAtLogin)
                            .onChange(of: launchAtLogin) { enabled in
                                do {
                                    try LoginItemManager.setEnabled(enabled)
                                    launchAtLogin = LoginItemManager.isEnabled
                                    launchError = nil
                                } catch {
                                    launchAtLogin = LoginItemManager.isEnabled
                                    launchError = UserFacingError.message(error)
                                }
                            }
                        if LoginItemManager.status == .requiresApproval {
                            Text(NSLocalizedString("Approve this app in System Settings → General → Login Items & Extensions, then reopen Settings.", comment: ""))
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        if let launchError {
                            Text(launchError)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.top, 18)
            .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.canvas)
    }

    private var iconPicker: some View {
        HStack(spacing: 14) {
            ForEach(AppIconStyle.allCases) { style in
                Button {
                    appIconStyleRaw = style.rawValue
                    AppSettings.appIconStyle = style
                    applyDockIcon(style)
                } label: {
                    VStack(spacing: 7) {
                        iconPreview(style)
                            .frame(width: 52, height: 52)
                            .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                        Text(style.label)
                            .font(.caption2)
                            .foregroundStyle(appIconStyleRaw == style.rawValue ? .primary : .secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(appIconStyleRaw == style.rawValue ? Theme.refinedIconFill : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(appIconStyleRaw == style.rawValue
                                    ? Color.accentColor.opacity(0.45)
                                    : Theme.hairline)
                    )
                }
                .buttonStyle(.plain)
                .help(NSLocalizedString("Apply this app icon", comment: ""))
            }
        }
    }

    @ViewBuilder
    private func iconPreview(_ style: AppIconStyle) -> some View {
        if let image = NSImage(contentsOfFile: Bundle.main.bundlePath + "/Contents/Resources/" + style.resourceName + ".icns") {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
        } else {
            Image(systemName: "app.fill")
                .resizable()
                .scaledToFit()
                .foregroundStyle(Color.accentColor)
        }
    }

    private func applyDockIcon(_ style: AppIconStyle) {
        guard let url = Bundle.main.url(forResource: style.resourceName, withExtension: "icns"),
              let icon = NSImage(contentsOf: url) else { return }
        NSApp.applicationIconImage = icon
    }

}

// MARK: - Server

private struct ServerSettingsPane: View {
    @EnvironmentObject var server: ServerManager
    @AppStorage(AppSettings.Keys.devecoPath)
    private var devecoPath = ""
    @AppStorage(AppSettings.Keys.basePort)
    private var basePort = 4096
    @AppStorage(AppSettings.Keys.autoStartServer)
    private var autoStartServer = true

    @State private var resolvedPath = ""
    @State private var cliVersion = ""
    @State private var cliProbeID = 0
    /// Guards the async path resolution: only the newest probe may publish.
    @State private var resolveID = 0
    @State private var updatingCLI = false
    @State private var updateStatus: String?
    @State private var updateFailed = false
    @AppStorage(AppSettings.Keys.nodePath)
    private var nodePath = ""
    @State private var resolvedNodePath = ""
    @State private var backupStatus: String?
    @State private var backupFailed = false
    @State private var showLogViewer = false
    @State private var diagnosticsCopied = false
    @State private var diagnosticsResetTask: Task<Void, Never>?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SettingsSection(
                    title: "deveco CLI",
                    subtitle: NSLocalizedString("Leave empty to auto-detect from common install paths and PATH.", comment: "")
                ) {
                    labeledField(NSLocalizedString("deveco CLI path", comment: ""), text: $devecoPath, placeholder: "/path/to/deveco") {
                        Button(NSLocalizedString("Browse…", comment: "")) { browse() }
                        Button(NSLocalizedString("Auto-detect", comment: "")) { autoDetectDeveco() }
                    }
                    statusLine(resolvedDisplay)
                    HStack(spacing: 8) {
                        Text(String(format: NSLocalizedString("deveco CLI version: %@", comment: ""),
                                    cliVersion.isEmpty ? "—" : cliVersion))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Button {
                            updateCLI()
                        } label: {
                            if updatingCLI {
                                ProgressView().controlSize(.mini)
                            } else {
                                Text(NSLocalizedString("Update CLI", comment: ""))
                            }
                        }
                        .controlSize(.small)
                        .disabled(updatingCLI)
                        Spacer()
                    }
                    if let status = updateStatus {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(updateFailed ? .red : .secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                SettingsSection(
                    title: "Node.js",
                    subtitle: NSLocalizedString("Optional override when deveco cannot find Node on PATH.", comment: "")
                ) {
                    labeledField(NSLocalizedString("Node.js path (optional)", comment: ""), text: $nodePath, placeholder: "/path/to/node") {
                        Button(NSLocalizedString("Auto-detect", comment: "")) { autoDetectNode() }
                    }
                    statusLine(resolvedNodeDisplay)
                }

                SettingsSection(
                    title: NSLocalizedString("Server Startup", comment: ""),
                    subtitle: NSLocalizedString("The managed local deveco server boots with the app.", comment: "")
                ) {
                    HStack {
                        Text(NSLocalizedString("Starting port", comment: ""))
                        Spacer()
                        TextField(NSLocalizedString("Port", comment: ""), value: $basePort, format: .number.grouping(.never))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 90)
                    }
                    Text(NSLocalizedString("The first port tried (default 4096). If it is busy the app picks the next free one.", comment: ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Toggle(NSLocalizedString("Start server automatically on launch", comment: ""), isOn: $autoStartServer)
                }

                SettingsSection(
                    title: NSLocalizedString("Diagnostics", comment: ""),
                    subtitle: NSLocalizedString("Inspect logs or copy a report for support.", comment: "")
                ) {
                    HStack {
                        Button(NSLocalizedString("Reveal Log Folder", comment: "")) { reveal(ServerManager.logFileURL) }
                        Button(NSLocalizedString("Reveal Data Folder", comment: "")) { reveal(ServerManager.dataDirectory) }
                        Button(NSLocalizedString("View Log…", comment: "")) { showLogViewer = true }
                        Spacer()
                    }
                    HStack {
                        Button(NSLocalizedString("Copy Diagnostics", comment: "")) {
                            // The report resolves the CLI and Node paths, which can
                            // shell out; it awaits that off the main thread.
                            Task { @MainActor in
                                let report = await server.diagnosticsReport()
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(report, forType: .string)
                                diagnosticsCopied = true
                                diagnosticsResetTask?.cancel()
                                diagnosticsResetTask = Task { @MainActor in
                                    try? await Task.sleep(nanoseconds: 1_600_000_000)
                                    guard !Task.isCancelled else { return }
                                    diagnosticsCopied = false
                                }
                            }
                        }
                        if diagnosticsCopied {
                            Label(NSLocalizedString("Copied", comment: ""), systemImage: "checkmark")
                                .font(.caption)
                                .foregroundStyle(.green)
                        }
                        Spacer()
                    }
                }

                SettingsSection(
                    title: NSLocalizedString("Backup", comment: ""),
                    subtitle: NSLocalizedString("Archive the deveco data directory. Restoring replaces current data and restarts the server.", comment: "")
                ) {
                    HStack {
                        Button(NSLocalizedString("Backup Now…", comment: "")) { backupPanel() }
                            .disabled(server.isRestoringData)
                        Button(NSLocalizedString("Restore from Backup…", comment: "")) { restorePanel() }
                            .disabled(server.isRestoringData)
                        Spacer()
                    }
                    if let status = backupStatus {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(backupFailed ? .red : .secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.top, 18)
            .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.canvas)
        .onAppear(perform: refreshResolved)
        .onDisappear {
            diagnosticsResetTask?.cancel()
            diagnosticsResetTask = nil
        }
        .sheet(isPresented: $showLogViewer) {
            LogViewerSheet()
        }
    }

    private var resolvedDisplay: String {
        if resolvedPath.isEmpty {
            return NSLocalizedString("Not found — install deveco or set a path above.", comment: "")
        }
        return String(format: NSLocalizedString("In use: %@", comment: ""), resolvedPath)
    }

    private var resolvedNodeDisplay: String {
        if resolvedNodePath.isEmpty {
            return NSLocalizedString("Node.js not found yet — it will be probed when the server starts.", comment: "")
        }
        return String(format: NSLocalizedString("In use: %@", comment: ""), resolvedNodePath)
    }

    @ViewBuilder
    private func labeledField<Actions: View>(
        _ label: String,
        text: Binding<String>,
        placeholder: String,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            HStack {
                TextField(placeholder, text: text)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { refreshResolved() }
                actions()
            }
        }
    }

    private func statusLine(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .truncationMode(.middle)
            .textSelection(.enabled)
    }

    private func refreshResolved() {
        resolvePaths { path in
            self.readCLIVersion(path)
        }
    }

    /// Both lookups may fall back to a blocking `/bin/sh -c "command -v …"`,
    /// so they run off the main actor; the settings pane used to hitch for a
    /// few hundred milliseconds every time it appeared.
    /// - Parameter onSuperseded: called only when this resolution lost to a
    ///   newer one *and* its completion was therefore skipped. Used by the CLI
    ///   update to reset its in-flight flag; the display-only caller passes nil.
    private func resolvePaths(
        then completion: ((String) -> Void)? = nil,
        onSuperseded: (() -> Void)? = nil
    ) {
        resolveID += 1
        let id = resolveID
        Task.detached(priority: .userInitiated) {
            let devecoPath = ServerManager.resolveDevecoExecutable()?.path ?? ""
            let nodePath = ServerManager.resolveNodeDirectory() ?? ""
            await MainActor.run {
                // A newer resolution (or a path the user just typed) wins for
                // display, but a pending completion still runs: its caller is
                // waiting on a path (e.g. an in-flight CLI update).
                let isCurrent = resolveID == id
                if isCurrent {
                    resolvedPath = devecoPath
                    resolvedNodePath = nodePath
                }
                // A completion that drives a side effect (CLI update) must not
                // act on a path superseded by a newer auto-detection.
                if isCurrent || completion == nil {
                    completion?(devecoPath)
                } else {
                    // …but that skipped completion was the only thing that
                    // would clear the caller's in-flight flag. Without this,
                    // Update CLI stayed disabled on "Updating…" forever.
                    onSuperseded?()
                }
            }
        }
    }

    private func autoDetectDeveco() {
        devecoPath = ""
        UserDefaults.standard.removeObject(forKey: AppSettings.Keys.devecoPathDetected)
        refreshResolved()
    }

    private func autoDetectNode() {
        nodePath = ""
        UserDefaults.standard.removeObject(forKey: AppSettings.Keys.nodePathDetected)
        refreshResolved()
    }

    /// Runs `deveco --version` off the main thread so the settings window
    /// never freezes while the CLI (a Node script) starts up.
    private func readCLIVersion(_ executablePath: String) {
        cliProbeID += 1
        let probeID = cliProbeID
        cliVersion = ""
        guard !executablePath.isEmpty else { return }
        Task.detached(priority: .utility) {
            let output = Self.runCLI(executablePath, arguments: ["--version"])
            // Only the newest probe may publish; an older CLI invocation can
            // finish last when the user switches paths quickly.
            await MainActor.run {
                guard cliProbeID == probeID else { return }
                cliVersion = output
            }
        }
    }

    private func updateCLI() {
        guard !updatingCLI else { return }
        // Prefer what is currently typed: the user may have changed the path
        // without pressing Return yet, and acting on the stale path would
        // upgrade the wrong CLI.
        let typed = devecoPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty {
            // Never silently fall back to the auto-detected CLI when the user
            // typed a path that is not executable.
            guard FileManager.default.isExecutableFile(atPath: typed) else {
                updateFailed = true
                updateStatus = NSLocalizedString("deveco CLI not found.", comment: "")
                return
            }
            performCLIUpdate(typed)
            return
        }
        // Auto-detection can shell out; wait for it instead of reading the
        // previous pane's result, which may be stale or still empty.
        updatingCLI = true
        updateStatus = NSLocalizedString("Updating…", comment: "")
        resolvePaths(then: { path in
            guard !path.isEmpty else {
                updatingCLI = false
                updateFailed = true
                updateStatus = NSLocalizedString("deveco CLI not found.", comment: "")
                return
            }
            self.performCLIUpdate(path)
        }, onSuperseded: {
            // A newer auto-detection replaced our lookup before it returned,
            // so the completion above never runs. Reset the button instead of
            // leaving it stuck on "Updating…" forever.
            updatingCLI = false
            updateStatus = NSLocalizedString("Update cancelled — try again.", comment: "")
        })
    }

    private func performCLIUpdate(_ executablePath: String) {
        guard !executablePath.isEmpty else {
            // The caller may already have shown "Updating…"; clear the flag so
            // the button cannot stay disabled on a path that does not exist.
            updatingCLI = false
            updateFailed = true
            updateStatus = NSLocalizedString("deveco CLI not found.", comment: "")
            return
        }
        updatingCLI = true
        updateFailed = false
        updateStatus = NSLocalizedString("Updating…", comment: "")
        cliProbeID += 1
        let probeID = cliProbeID
        Task.detached(priority: .utility) {
            let result = Self.updateDevecoCLI(executablePath)
            let version = result.succeeded
                ? Self.runCLI(executablePath, arguments: ["--version"])
                : ""
            await MainActor.run {
                updatingCLI = false
                if result.succeeded {
                    updateFailed = false
                    updateStatus = NSLocalizedString("Updated", comment: "")
                } else if result.detail.isEmpty {
                    updateFailed = true
                    updateStatus = NSLocalizedString("Update failed. Run `deveco upgrade` in Terminal for details.", comment: "")
                } else {
                    updateFailed = true
                    updateStatus = String(
                        format: NSLocalizedString("Update failed: %@", comment: ""),
                        result.detail
                    )
                }
                if !version.isEmpty, cliProbeID == probeID {
                    cliVersion = version
                } else if cliProbeID == probeID {
                    readCLIVersion(executablePath)
                }
            }
        }
    }

    /// `deveco upgrade` picks the right package manager itself. If an older
    /// CLI does not know the command, fall back to the published stable tag —
    /// never `@latest`, which currently points at an older release.
    nonisolated private static func updateDevecoCLI(_ executablePath: String) -> (succeeded: Bool, detail: String) {
        let executable = URL(fileURLWithPath: executablePath)
        let environment = ServerManager.cliEnvironment(executable: executable)
        var detail = ""
        let upgrade = runProcess(executablePath, arguments: ["upgrade"],
                                 environment: environment, timeout: 240)
        if let upgrade {
            if upgrade.status == 0 { return (true, "") }
            detail = firstLine(upgrade.stderr) ?? firstLine(upgrade.stdout) ?? ""
            if !detail.lowercased().contains("unknown command") {
                return (false, detail)
            }
        }
        let npm = runProcess("/usr/bin/env",
                             arguments: ["npm", "install", "-g", "@deveco/deveco-code@stable"],
                             environment: environment, timeout: 240)
        if let npm {
            if npm.status == 0 { return (true, "") }
            detail = firstLine(npm.stderr) ?? firstLine(npm.stdout) ?? detail
        }
        return (false, detail)
    }

    nonisolated private static func runCLI(_ executable: String, arguments: [String]) -> String {
        let environment = ServerManager.cliEnvironment(
            executable: URL(fileURLWithPath: executable)
        )
        guard let result = runProcess(executable, arguments: arguments,
                                      environment: environment, timeout: 20),
              result.status == 0 else { return "" }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated private static func firstLine(_ text: String) -> String? {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty })
            .map { String($0.prefix(180)) }
    }

    /// Runs a CLI helper with a hard timeout and file-backed output, so a
    /// chatty updater cannot fill a pipe buffer and block the wait.
    nonisolated private static func runProcess(
        _ executable: String,
        arguments: [String],
        environment: [String: String]?,
        timeout: TimeInterval
    ) -> (status: Int32, stdout: String, stderr: String)? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        if let environment { task.environment = environment }

        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("deveco-cli-\(UUID().uuidString).out")
        let errorURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("deveco-cli-\(UUID().uuidString).err")
        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        FileManager.default.createFile(atPath: errorURL.path, contents: nil)
        defer {
            try? FileManager.default.removeItem(at: outputURL)
            try? FileManager.default.removeItem(at: errorURL)
        }
        guard let outputHandle = try? FileHandle(forWritingTo: outputURL),
              let errorHandle = try? FileHandle(forWritingTo: errorURL) else { return nil }
        task.standardOutput = outputHandle
        task.standardError = errorHandle
        defer {
            try? outputHandle.close()
            try? errorHandle.close()
        }

        guard (try? task.run()) != nil else { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while task.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if task.isRunning {
            task.terminate()
            Thread.sleep(forTimeInterval: 0.2)
            if task.isRunning { kill(task.processIdentifier, SIGKILL) }
            task.waitUntilExit()
            return (124, "", "Timed out after \(Int(timeout))s")
        }
        let stdout = (try? String(contentsOf: outputURL, encoding: .utf8)) ?? ""
        let stderr = (try? String(contentsOf: errorURL, encoding: .utf8)) ?? ""
        return (task.terminationStatus, stdout, stderr)
    }

    private func browse() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/usr/local/bin")
        panel.prompt = NSLocalizedString("Use This Binary", comment: "")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        devecoPath = url.path
        refreshResolved()
    }

    private func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func backupPanel() {
        // A second backup/restore started while one owns the data directory
        // would race its stop/swap/start sequence and release the gate early.
        guard !server.isRestoringData else { return }
        let panel = NSSavePanel()
        let stamp = DateFormatter.timestamp()
        panel.nameFieldStringValue = "deveco-backup-\(stamp).zip"
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        backupStatus = NSLocalizedString("Backing up…", comment: "")
        let shouldRestart = server.state == .running || server.state == .starting
        // Claim the gate synchronously before yielding, so a quick second
        // click cannot slip past the guard before the Task begins.
        server.beginDataTransfer()
        let server = server
        Task {
            // `ditto` must not snapshot a live server: `deveco serve` writes
            // its SQLite database continuously, and a mid-transaction copy
            // can restore into a corrupted session store — exactly when the
            // backup matters most. Match the restore flow: stop → copy → boot,
            // with the lifecycle gate held throughout. Without the gate a
            // foreground `start()` (app activation, status re-probe) can boot
            // a server between `stopAndWait()` and `ditto`.
            let stopped = await server.stopAndWait()
            guard stopped else {
                await MainActor.run {
                    server.endDataTransfer()
                    backupFailed = true
                    backupStatus = String(
                        format: NSLocalizedString("Backup failed: %@", comment: ""),
                        NSLocalizedString("The server did not stop.", comment: "")
                    )
                }
                return
            }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try ServerManager.backupData(to: url)
                }.value
                await MainActor.run {
                    server.endDataTransfer()
                    backupFailed = false
                    backupStatus = String(
                        format: NSLocalizedString("Backed up to %@.", comment: ""),
                        url.lastPathComponent
                    )
                    if shouldRestart { server.start() }
                }
            } catch {
                await MainActor.run {
                    server.endDataTransfer()
                    backupFailed = true
                    backupStatus = String(
                        format: NSLocalizedString("Backup failed: %@", comment: ""),
                        UserFacingError.message(error)
                    )
                    if shouldRestart { server.start() }
                }
            }
        }
    }

    private func restorePanel() {
        guard !server.isRestoringData else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.zip]
        panel.message = NSLocalizedString("Choose a deveco backup archive", comment: "")
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Restore this backup?", comment: "")
        alert.informativeText = NSLocalizedString("Current session data will be replaced and the server restarted. This cannot be undone.", comment: "")
        alert.addButton(withTitle: NSLocalizedString("Restore", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        alert.alertStyle = .warning
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        backupStatus = NSLocalizedString("Restoring…", comment: "")
        let shouldRestart = server.state == .running || server.state == .starting
        // Hold the lifecycle gate across the whole swap: a start() that slips
        // in between stopAndWait() and the directory move would recreate an
        // empty data directory and break the restore (with the old data
        // orphaned as an unreferenced backup folder). Claim it before the
        // Task yields so another transfer cannot enter the same window.
        server.beginDataTransfer()
        let server = server
        Task {
            // Wait for the old server group to actually exit before swapping
            // the data directory; a live server may still hold its files.
            let stopped = await server.stopAndWait()
            guard stopped else {
                await MainActor.run {
                    server.endDataTransfer()
                    backupFailed = true
                    backupStatus = String(
                        format: NSLocalizedString("Restore failed: %@", comment: ""),
                        NSLocalizedString("The server did not stop.", comment: "")
                    )
                }
                return
            }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try ServerManager.restoreData(from: url)
                }.value
                await MainActor.run {
                    server.endDataTransfer()
                    backupFailed = false
                    backupStatus = String(
                        format: NSLocalizedString("Restored from %@.", comment: ""),
                        url.lastPathComponent
                    )
                    if shouldRestart { server.start() }
                }
            } catch {
                await MainActor.run {
                    server.endDataTransfer()
                    backupFailed = true
                    backupStatus = String(
                        format: NSLocalizedString("Restore failed: %@", comment: ""),
                        UserFacingError.message(error)
                    )
                    if shouldRestart { server.start() }
                }
            }
        }
    }
}

private extension DateFormatter {
    static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return formatter.string(from: Date())
    }
}

// MARK: - Chat

private struct ChatSettingsPane: View {
    @EnvironmentObject var providers: ProviderStore

    @AppStorage(AppSettings.Keys.sendOnEnter)
    private var sendOnEnter = true
    @AppStorage(AppSettings.Keys.chatFontSize)
    private var chatFontSize = 14.0
    @AppStorage(AppSettings.Keys.autoScroll)
    private var autoScroll = true
    @AppStorage(AppSettings.Keys.expandThinking)
    private var expandThinking = false
    @AppStorage(AppSettings.Keys.defaultSessionModel)
    private var defaultSessionModel = ""
    @AppStorage(AppSettings.Keys.defaultAccessMode)
    private var defaultAccessMode = SessionAccessMode.ask.rawValue
    @AppStorage(AppSettings.Keys.notifyOnComplete)
    private var notifyOnComplete = false
    @AppStorage(AppSettings.Keys.playSoundOnComplete)
    private var playSoundOnComplete = false
    @AppStorage(AppSettings.Keys.notifyOnlyWhenBackground)
    private var notifyOnlyWhenBackground = true
    @AppStorage(AppSettings.Keys.savePromptHistory)
    private var savePromptHistory = true
    /// UserDefaults isn't observable. Post a notification whenever prompt
    /// history changes so open settings panes can refresh the clear button.
    @State private var promptHistoryCount = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SettingsSection(
                    title: NSLocalizedString("Conversation", comment: ""),
                    subtitle: NSLocalizedString("Composer behavior and transcript rendering.", comment: "")
                ) {
                    Toggle(NSLocalizedString("Enter sends message (Shift+Enter inserts newline)", comment: ""), isOn: $sendOnEnter)
                    Toggle(NSLocalizedString("Follow streaming output while generating", comment: ""), isOn: $autoScroll)
                    Toggle(NSLocalizedString("Expand Thinking sections by default", comment: ""), isOn: $expandThinking)
                }

                SettingsSection(
                    title: NSLocalizedString("Notifications", comment: ""),
                    subtitle: NSLocalizedString("Alerts for completed generations.", comment: "")
                ) {
                    Toggle(NSLocalizedString("Notify when a generation completes", comment: ""), isOn: $notifyOnComplete)
                        .onChange(of: notifyOnComplete) { enabled in
                            if enabled {
                                UNUserNotificationCenter.current()
                                    .requestAuthorization(options: [.alert, .sound]) { _, _ in }
                            }
                        }
                    Toggle(NSLocalizedString("Play a sound when a generation completes", comment: ""), isOn: $playSoundOnComplete)
                    Toggle(NSLocalizedString("Only notify for background sessions", comment: ""), isOn: $notifyOnlyWhenBackground)
                        .disabled(!notifyOnComplete)
                }

                SettingsSection(
                    title: NSLocalizedString("History & Text", comment: ""),
                    subtitle: NSLocalizedString("Prompt recall and transcript typography.", comment: "")
                ) {
                    Toggle(NSLocalizedString("Remember sent prompts for history recall", comment: ""), isOn: $savePromptHistory)
                    HStack {
                        Button(NSLocalizedString("Clear Prompt History", comment: "")) {
                            AppSettings.promptHistory = []
                            promptHistoryCount = 0
                        }
                        .controlSize(.small)
                        .disabled(!savePromptHistory || promptHistoryCount == 0)
                        Spacer()
                    }
                    HStack {
                        Text(NSLocalizedString("Chat text size", comment: ""))
                        Spacer()
                        Stepper(
                            "\(Int(chatFontSize)) pt",
                            value: $chatFontSize,
                            in: ChatTypography.minFontSize...ChatTypography.maxFontSize,
                            step: 1
                        )
                        .fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text(NSLocalizedString("Preview", comment: ""))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(NSLocalizedString("Readable replies, clear code blocks, and comfortable tool output.", comment: ""))
                            .font(.system(size: ChatTypography.body(chatFontSize)))
                            .lineSpacing(ChatTypography.lineSpacing(chatFontSize))
                        Text(NSLocalizedString("let answer = 42", comment: ""))
                            .font(.system(size: ChatTypography.code(chatFontSize), design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.subtleFill, in: RoundedRectangle(cornerRadius: 8))
                }

                SettingsSection(
                    title: NSLocalizedString("Default model for new sessions", comment: ""),
                    subtitle: NSLocalizedString("Preselected in the chat header. Server default is used when unset.", comment: "")
                ) {
                    Picker("", selection: $defaultSessionModel) {
                        Text(NSLocalizedString("Server default", comment: "")).tag("")
                        ForEach(providers.allModelChoices) { choice in
                            Text("\(choice.provider) · \(choice.name)").tag(choice.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 320, alignment: .leading)
                }

                SettingsSection(
                    title: NSLocalizedString("Default access mode for new sessions", comment: ""),
                    subtitle: NSLocalizedString("New conversations start in this approval mode. Existing conversations keep their own.", comment: "")
                ) {
                    Picker("", selection: $defaultAccessMode) {
                        ForEach(SessionAccessMode.allCases) { mode in
                            Text(mode.label).tag(mode.rawValue)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 320, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.top, 18)
            .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.canvas)
        .onAppear { promptHistoryCount = AppSettings.promptHistory.count }
        .onReceive(NotificationCenter.default.publisher(for: .promptHistoryDidChange)) { _ in
            promptHistoryCount = AppSettings.promptHistory.count
        }
    }
}


// MARK: - Permissions (saved allow / deny rules)

private struct PermissionsSettingsPane: View {
    @EnvironmentObject var providers: ProviderStore
    @EnvironmentObject var store: SessionStore
    @State private var ruleSearch = ""

    private var filteredSavedPermissions: [SavedPermission] {
        let query = ruleSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return providers.savedPermissions }
        return providers.savedPermissions.filter { saved in
            (saved.resource ?? saved.id).localizedCaseInsensitiveContains(query)
                || (saved.action ?? "").localizedCaseInsensitiveContains(query)
        }
    }

    private var filteredDeniedRules: [String] {
        let query = ruleSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return store.deniedPermissionRules }
        return store.deniedPermissionRules.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SettingsSection(
                    title: NSLocalizedString("Approval rules", comment: ""),
                    subtitle: NSLocalizedString("Review what the agent is allowed or denied to run automatically.", comment: "")
                ) {
                    TextField(NSLocalizedString("Search rules", comment: ""), text: $ruleSearch)
                        .textFieldStyle(.roundedBorder)
                }

                SettingsSection(
                    title: NSLocalizedString("Saved permission rules", comment: ""),
                    subtitle: NSLocalizedString("These were granted with “Always allow” on permission cards. Tools matching them run without asking — revoke any you no longer trust.", comment: "")
                ) {
                    if filteredSavedPermissions.isEmpty {
                        emptyRow(NSLocalizedString("No saved permission rules.", comment: ""))
                    } else {
                        LazyVStack(spacing: 0) {
                            ForEach(filteredSavedPermissions) { saved in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(saved.resource ?? saved.id)
                                            .font(.system(size: 12, design: .monospaced))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Text(saved.action ?? "")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button(NSLocalizedString("Revoke", comment: "")) {
                                        Task { await providers.deleteSavedPermission(saved) }
                                    }
                                    .controlSize(.small)
                                }
                                .padding(.vertical, 8)
                                .padding(.horizontal, 10)
                                if saved.id != filteredSavedPermissions.last?.id {
                                    Divider()
                                }
                            }
                        }
                        .background(Theme.subtleFill, in: RoundedRectangle(cornerRadius: 8))
                    }
                }

                SettingsSection(
                    title: NSLocalizedString("Always denied", comment: ""),
                    subtitle: NSLocalizedString("These were refused with “Deny” on permission cards. Matching requests are rejected without asking — revoke one to be asked again.", comment: "")
                ) {
                    HStack {
                        Spacer()
                        Button(NSLocalizedString("Clear all denied", comment: "")) {
                            store.clearDeniedPermissionRules()
                        }
                        .controlSize(.small)
                        .disabled(store.deniedPermissionRules.isEmpty)
                    }
                    if filteredDeniedRules.isEmpty {
                        emptyRow(NSLocalizedString("No denied rules.", comment: ""))
                    } else {
                        LazyVStack(spacing: 0) {
                            ForEach(filteredDeniedRules, id: \.self) { rule in
                                let parts = Self.split(rule)
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(parts.resource.isEmpty ? parts.action : parts.resource)
                                            .font(.system(size: 12, design: .monospaced))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Text(parts.action)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button(NSLocalizedString("Revoke", comment: "")) {
                                        store.revokeDeniedPermissionRule(rule)
                                    }
                                    .controlSize(.small)
                                }
                                .padding(.vertical, 8)
                                .padding(.horizontal, 10)
                                if rule != filteredDeniedRules.last {
                                    Divider()
                                }
                            }
                        }
                        .background(Theme.subtleFill, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.top, 18)
            .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.canvas)
        .onAppear {
            Task { await providers.loadSavedPermissions() }
        }
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 16)
    }

    /// Splits "permission|pattern" on the first bar only; patterns may
    /// themselves contain one.
    private static func split(_ rule: String) -> (action: String, resource: String) {
        guard let bar = rule.firstIndex(of: "|") else { return (rule, "") }
        return (String(rule[..<bar]), String(rule[rule.index(after: bar)...]))
    }
}

// MARK: - Usage

private struct UsageSettingsPane: View {
    @EnvironmentObject var store: SessionStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SettingsSection(
                    title: NSLocalizedString("Project usage", comment: ""),
                    subtitle: NSLocalizedString("Aggregate activity reported by the local deveco server.", comment: "")
                ) {
                if let total = store.usage?.total {
                    HStack(spacing: 20) {
                        statItem("\(safeInt(total.sessions ?? 0))", NSLocalizedString("Sessions", comment: ""))
                        statItem("\(safeInt(total.messages ?? 0))", NSLocalizedString("Messages", comment: ""))
                        statItem(String(format: "$%.2f", total.cost ?? 0), NSLocalizedString("Cost", comment: ""))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    emptyRow(NSLocalizedString("No usage data yet.", comment: ""))
                }
                }

                if let models = store.usage?.models, !models.isEmpty {
                    SettingsSection(title: NSLocalizedString("By model", comment: "")) {
                        LazyVStack(spacing: 0) {
                            ForEach(models) { model in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("\(model.providerID ?? "?") · \(model.modelID ?? "?")")
                                            .font(.system(size: 12, weight: .medium))
                                            .lineLimit(1)
                                        Text(String(
                                            format: NSLocalizedString("%lld messages", comment: ""),
                                            Int64(safeInt(model.messages ?? 0))
                                        ))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(String(format: "$%.2f", model.cost ?? 0))
                                        .font(.callout.weight(.medium))
                                }
                                .padding(.vertical, 8)
                                .padding(.horizontal, 10)
                                if model.id != models.last?.id {
                                    Divider()
                                }
                            }
                        }
                        .background(Theme.subtleFill, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.top, 18)
            .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.canvas)
        .onAppear {
            Task { await store.loadUsage() }
        }
    }

    private func statItem(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.title3.weight(.semibold))
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 12)
    }
}

// MARK: - About

private struct AboutSettingsPane: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SettingsSection(
                    title: NSLocalizedString("DevEco Code Desktop", comment: ""),
                    subtitle: String(
                        format: NSLocalizedString("Version %@ (%@)", comment: ""),
                        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?",
                        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
                    )
                ) {
                    HStack(spacing: 12) {
                        Image(nsImage: NSApp.applicationIconImage)
                            .resizable()
                            .frame(width: 56, height: 56)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(NSLocalizedString("A native macOS client for the local deveco CLI — sessions, streaming, approvals, diffs, and model management.", comment: ""))
                                .font(.callout)
                            Text(NSLocalizedString("Protocol and UX reference: opencode (MIT) and OpenAI Codex (Apache-2.0). Design learned from their public sources; all code here is original Swift.", comment: ""))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                SettingsSection(title: NSLocalizedString("Build Information", comment: "")) {
                    VStack(alignment: .leading, spacing: 6) {
                    infoRow(
                        NSLocalizedString("Bundle ID", comment: "About"),
                        Bundle.main.bundleIdentifier ?? "—"
                    )
                    infoRow(
                        NSLocalizedString("Install path", comment: "About"),
                        Bundle.main.bundleURL.path
                    )
                    infoRow(
                        NSLocalizedString("Build time", comment: "About"),
                        Bundle.main.object(forInfoDictionaryKey: "DevEcoBuildTime") as? String ?? "—"
                    )
                    infoRow(
                        NSLocalizedString("Git commit", comment: "About"),
                        Bundle.main.object(forInfoDictionaryKey: "DevEcoGitCommit") as? String ?? "—"
                    )
                    }
                }

                SettingsSection(title: NSLocalizedString("Diagnostics", comment: "")) {
                    Text(String(
                    format: NSLocalizedString("Logs: %@", comment: ""),
                    "`log stream --predicate 'subsystem == \"com.local.deveco-codesktop\"'`"
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.top, 18)
            .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.canvas)
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
            Spacer()
            Text(value)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }
}

// MARK: - Log viewer

/// Live tail of the managed server's log output (same content as server.log).
private struct LogViewerSheet: View {
    @EnvironmentObject var server: ServerManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(NSLocalizedString("Server log", comment: ""))
                    .font(.headline)
                Text(String(
                    format: NSLocalizedString("%lld chars", comment: ""),
                    Int64(server.logSnapshot.count)
                ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(NSLocalizedString("Copy All", comment: "")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(server.logSnapshot, forType: .string)
                }
                .controlSize(.small)
                Button(NSLocalizedString("Done", comment: "")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(14)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    Text(server.logSnapshot.isEmpty ? NSLocalizedString("(no output yet)", comment: "") : server.logSnapshot)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .id("log-bottom")
                }
                .onChange(of: server.logSnapshot.count) { _ in
                    proxy.scrollTo("log-bottom", anchor: .bottom)
                }
            }
        }
        .frame(width: 720, height: 480)
        .onAppear { server.beginLogViewer() }
        .onDisappear { server.endLogViewer() }
    }
}

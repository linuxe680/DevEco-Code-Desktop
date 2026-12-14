import SwiftUI
import AppKit
import UniformTypeIdentifiers

extension Notification.Name {
    static let openQuickSwitch = Notification.Name("com.deveco.openQuickSwitch")
    static let exportSelectedSession = Notification.Name("com.deveco.exportSelectedSession")
    static let openWorkPanel = Notification.Name("com.deveco.openWorkPanel")
    static let openContextPanel = Notification.Name("com.deveco.openContextPanel")
    static let openConversationSearch = Notification.Name("com.deveco.openConversationSearch")
    static let toggleSidebar = Notification.Name("com.deveco.toggleSidebar")
    static let scrollTranscriptToTop = Notification.Name("com.deveco.scrollTranscriptToTop")
    static let scrollTranscriptToBottom = Notification.Name("com.deveco.scrollTranscriptToBottom")
    static let openModelsSettings = Notification.Name("com.deveco.openModelsSettings")
    static let insertSkill = Notification.Name("com.deveco.insertSkill")
    static let insertSkillFromSettings = Notification.Name("com.deveco.insertSkillFromSettings")
}

extension NotificationCenter {
    /// Window-scoped UI commands. Posting with `object: nil` reached every
    /// ContentView, so ⌘K/⌘F/⌘B toggled state in all windows at once.
    static func postToKeyWindow(_ name: Notification.Name) {
        NotificationCenter.default.post(name: name, object: NSApp.keyWindow?.windowNumber)
    }

    /// Shared guard for views that handle window-scoped commands.
    static func isForThisWindow(_ note: Notification, _ windowNumber: Int?) -> Bool {
        guard let target = note.object as? Int else { return true }
        return target == windowNumber
    }
}

struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    /// The single main window. A second `WindowGroup` window is closed as soon
    /// as it appears so the app stays single-window even if macOS restores an
    /// old multi-window state or a window is opened through another path.
    @MainActor private static weak var activeMainWindow: NSWindow?
    /// SwiftUI's `openWindow` action, installed by a zero-size view inside the
    /// scene. It is the only reliable way to recreate the scene after the user
    /// closes the last window (tabbing is disabled, so `newWindowForTab:` is a
    /// no-op).
    @MainActor private static var openWindowAction: (() -> Void)?
    /// Window-scoped commands issued while no window exists. They are replayed
    /// by `ContentView.onAppear`; posting them immediately would reach no
    /// receiver and silently do nothing.
    @MainActor private static var pendingCommands: [Notification.Name] = []

    private final class AccessorView: NSView {
        weak var configuredWindow: NSWindow?
    }

    func makeNSView(context: Context) -> NSView {
        let view = AccessorView(frame: .zero)
        DispatchQueue.main.async {
            onWindow(view.window)
            if let window = view.window {
                Self.enforceSingleWindow(window)
            }
        }
        // Fill the usable screen for the main window. This used to be gated by
        // a UserDefaults flag, which made it a once-in-a-lifetime fill: after
        // the first launch the window always restored its old (often smaller)
        // frame. Stray second windows are closed by `enforceSingleWindow`.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak view] in
            guard let window = view?.window,
                  !window.styleMask.contains(.fullScreen) else { return }
            window.setFrame(Self.fillFrame(for: window), display: true)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let accessor = nsView as? AccessorView, accessor.configuredWindow !== nsView.window {
            accessor.configuredWindow = nsView.window
        }
        DispatchQueue.main.async { onWindow(nsView.window) }
    }

    @MainActor static func fillFrame(for window: NSWindow) -> NSRect {
        let screen = window.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 40, y: 40, width: 1440, height: 900)
        let minSize = NSSize(width: 940, height: 620)
        return NSRect(
            x: visible.minX,
            y: visible.minY,
            width: max(minSize.width, visible.width),
            height: max(minSize.height, visible.height)
        )
    }

    @MainActor private static func enforceSingleWindow(_ window: NSWindow) {
        if let previous = activeMainWindow, previous !== window {
            previous.close()
        }
        activeMainWindow = window
        window.tabbingMode = .disallowed
        // macOS state restoration can bring the main window back minimized,
        // which looks like the app failed to launch. Always show it.
        if window.isMiniaturized { window.deminiaturize(nil) }
    }

    /// Brings the single main window back from minimized/hidden state.
    /// Returns false when no main window has been created yet.
    @MainActor static func focusMainWindow() -> Bool {
        guard let window = activeMainWindow else { return false }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        // A closed-but-not-yet-deallocated window still exists here, but
        // `makeKeyAndOrderFront` may not bring it back. Report the truth so
        // the caller can fall through to `openWindow` and recreate the scene.
        return window.isVisible
    }

    @MainActor static func installOpenAction(_ action: @escaping () -> Void) {
        openWindowAction = action
    }

    /// Brings the main window back, recreating it when the user closed it.
    /// Returns false only when the scene has not installed its action yet.
    @MainActor @discardableResult static func openMainWindow() -> Bool {
        if focusMainWindow() { return true }
        activeMainWindow = nil
        guard let openWindowAction else { return false }
        openWindowAction()
        return true
    }

    /// Runs a window-scoped command, recreating the main window first when the
    /// user closed it.
    @MainActor static func performInMainWindow(_ name: Notification.Name) {
        if focusMainWindow() {
            NotificationCenter.postToKeyWindow(name)
            return
        }
        pendingCommands.append(name)
        if !openMainWindow() {
            pendingCommands.removeLast()
        }
    }

    @MainActor static func consumePendingCommands() -> [Notification.Name] {
        defer { pendingCommands = [] }
        return pendingCommands
    }

    /// True when the single main window is on screen (minimized does not count).
    @MainActor static var hasVisibleWindow: Bool {
        if activeMainWindow?.isVisible == true { return true }
        return NSApp.windows.contains { $0.isVisible && !($0 is NSPanel) }
    }

}

struct ContentView: View {

    @EnvironmentObject var server: ServerManager
    @EnvironmentObject var store: SessionStore
    @State private var windowNumber: Int?
    @EnvironmentObject var providers: ProviderStore
    @EnvironmentObject var tooling: ToolingStore
    @State private var showSwitcher = false
    @State private var workPanelOpen = false
    @State private var showSearch = false
    @State private var pendingSkillName: String?
    @AppStorage(AppSettings.Keys.sidebarHidden) private var sidebarHidden = false

    var body: some View {
        VStack(spacing: 0) {
            mainWorkspace

            // The status strip sits under the panes so the sidebar and chat
            // headers keep the window's top edge (and the traffic lights).
            // It used to render above them, where it covered the close /
            // minimize / zoom buttons and pushed every header down.
            if server.state != .running || store.isReconnecting || store.streamRejected {
                Divider()
                ConnectionStatusStrip()
            }

            if store.updateAvailable {
                Divider()
                updateBanner
            }
            // The strip above already renders the server's own failure text.
            // Showing it again in this banner duplicated the same sentence at
            // the bottom of the window.
            if activeBannerError() != nil {
                Divider()
                bannerErrorView
            }
        }
        // Pull each pane's own top row up under the hidden titlebar so the
        // traffic lights share it — no separate full-width strip above.
        .ignoresSafeArea(.container, edges: .top)
        .background(WindowChromeConfigurator())
        .onAppear {
            // Detect the required deveco CLI up front, regardless of the
            // auto-start setting, so a missing runtime produces an install
            // prompt on entry instead of only after a failed boot.
            if server.cliAvailability == .unknown {
                server.checkCLIInstallation()
            }
            if server.state == .stopped && AppSettings.autoStartServer {
                server.start()
            }
            store.serverDefaultModel = providers.defaultModel
            store.updateModelCatalog(
                providers.allModelIDs,
                isComplete: providers.isModelCatalogReady
            )
        }
        .onChange(of: providers.defaultModel) { _ in
            store.serverDefaultModel = providers.defaultModel
            store.updateModelCatalog(
                providers.allModelIDs,
                isComplete: providers.isModelCatalogReady
            )
        }
        .onChange(of: providers.allModelChoices) { _ in
            store.updateModelCatalog(
                providers.allModelIDs,
                isComplete: providers.isModelCatalogReady
            )
        }
        .onChange(of: providers.isModelCatalogReady) { isComplete in
            store.updateModelCatalog(
                providers.allModelIDs,
                isComplete: isComplete
            )
        }
        .onChange(of: tooling.skills) { skills in
            store.refreshCommandsWithToolingSkills(skills)
        }
        .onReceive(NotificationCenter.default.publisher(for: .openQuickSwitch), perform: handleQuickSwitch)
        .onReceive(NotificationCenter.default.publisher(for: .exportSelectedSession), perform: handleExportSession)
        .onReceive(NotificationCenter.default.publisher(for: .openWorkPanel), perform: handleOpenWorkPanel)
        .onReceive(NotificationCenter.default.publisher(for: .openContextPanel), perform: handleOpenContextPanel)
        .onReceive(NotificationCenter.default.publisher(for: .openConversationSearch), perform: handleOpenConversationSearch)
        .onReceive(NotificationCenter.default.publisher(for: .toggleSidebar), perform: handleToggleSidebar)
        .onReceive(NotificationCenter.default.publisher(for: .insertSkill)) { note in
            guard isForThisWindow(note), let name = note.object as? String else { return }
            pendingSkillName = name
            NotificationCenter.postToKeyWindow(.insertSkillFromSettings)
        }
        .onReceive(NotificationCenter.default.publisher(for: .insertSkillFromSettings)) { note in
            guard isForThisWindow(note), let name = pendingSkillName else { return }
            pendingSkillName = nil
            store.insertSkillFromSettings(name)
        }
        .onChange(of: store.selectedSessionID) { id in
            syncWorkPanel(for: id)
        }
        .sheet(isPresented: $showSwitcher) {
            GlobalCommandPaletteView()
        }
        .onChange(of: store.pendingPermissions.count) { _ in
            updateDockBadge()
        }
        .onChange(of: store.pendingQuestions.count) { _ in
            updateDockBadge()
        }
        .onAppear {
            updateDockBadge()
            // Commands issued while the window was closed (menu-bar quick
            // switch, Dock menu) could not reach a view; replay them now.
            let pending = WindowAccessor.consumePendingCommands()
            if !pending.isEmpty {
                DispatchQueue.main.async {
                    for name in pending {
                        NotificationCenter.default.post(name: name, object: nil)
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            updateDockBadge()
        }
        .overlay {
            if server.needsCLISetup {
                SetupCard(
                    onChooseBinary: { chooseBinary() },
                    onRetry: { server.start() },
                    onOpenSettings: { Self.openSettings() }
                )
                .frame(maxWidth: 460)
            }
        }
        .onChange(of: server.baseURL) { url in
            if let url {
                store.currentServerBaseURLProvider = { server.baseURL }
                store.fallbackDirectory = server.projectDirectory.path
                store.connect(baseURL: url)
                providers.connect(baseURL: url)
                tooling.connect(baseURL: url)
                tooling.configureLocation(
                    directory: server.projectDirectory.path,
                    workspace: nil
                )
            } else {
                store.disconnect()
                store.fallbackDirectory = nil
                providers.disconnect()
                tooling.disconnect()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            server.recheckHealthIfNeeded()
        }
        .background(WindowAccessor { window in
            windowNumber = window?.windowNumber
        })
    }

    private func handleQuickSwitch(_ note: Notification) {
        guard isForThisWindow(note) else { return }
        showSwitcher = true
    }

    private func handleExportSession(_ note: Notification) {
        guard isForThisWindow(note) else { return }
        exportSession(store.selectedSession)
    }

    private func handleOpenWorkPanel(_ note: Notification) {
        guard isForThisWindow(note) else { return }
        workPanelOpen = true
        store.setWorkPanelTab(.review)
        if let id = store.selectedSessionID {
            store.workPanelOpenBySession[id] = true
        }
    }

    private func handleOpenContextPanel(_ note: Notification) {
        guard isForThisWindow(note) else { return }
        workPanelOpen = true
        store.setWorkPanelTab(.context)
        if let id = store.selectedSessionID {
            store.workPanelOpenBySession[id] = true
        }
    }

    private func handleOpenConversationSearch(_ note: Notification) {
        guard isForThisWindow(note) else { return }
        showSearch = true
    }

    private func handleToggleSidebar(_ note: Notification) {
        guard isForThisWindow(note) else { return }
        sidebarHidden.toggle()
    }

    private func syncWorkPanel(for id: String?) {
        guard let id else {
            workPanelOpen = false
            return
        }
        let isOpen = store.workPanelOpenBySession[id] ?? false
        workPanelOpen = isOpen
    }

    private var mainWorkspace: some View {
        HSplitView {
            if !sidebarHidden {
                SessionListView()
                    .frame(minWidth: 240, idealWidth: 275, maxWidth: 300)
            }
            ChatView(
                showSearch: $showSearch,
                section: .constant(.sessions),
                openWorkPanelTab: { tab in
                    workPanelOpen = true
                    store.setWorkPanelTab(tab)
                    if let id = store.selectedSessionID {
                        store.workPanelOpenBySession[id] = true
                    }
                },
                windowNumber: windowNumber
            )
                .frame(minWidth: 460)
            if workPanelOpen {
                WorkPanelView(isOpen: $workPanelOpen)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var bannerErrorView: some View {
        let error = activeBannerError() ?? ""
        return HStack {
            Image(systemName: "exclamationmark.triangle")
            Text(UserFacingError.sanitize(error))
                .font(.caption)
                .lineLimit(2)
            Spacer()
            Button(NSLocalizedString("Dismiss", comment: "")) {
                store.errorMessage = nil
                providers.errorMessage = nil
                server.errorMessage = nil
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.bannerWarning)
    }

    private func activeBannerError() -> String? {
        if let error = store.errorMessage { return error }
        if let error = providers.errorMessage { return error }
        guard server.state == .running else { return nil }
        return server.errorMessage
    }

    private var updateBanner: some View {
        HStack {
            Image(systemName: "arrow.up.circle")
                .foregroundStyle(.blue)
            Text(NSLocalizedString("A new deveco version is available.", comment: ""))
                .font(.caption)
            Spacer()
            Button(NSLocalizedString("Dismiss", comment: "")) {
                store.updateAvailable = false
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.bannerInfo)
    }

    /// Legacy callers still post with `object: nil`; treat those as broadcast
    /// (the in-app toolbar buttons only affect the window they belong to via
    /// SwiftUI bindings, not through these notifications).
    private func isForThisWindow(_ note: Notification) -> Bool {
        NotificationCenter.isForThisWindow(note, windowNumber)
    }

    static func openSettings(pane: SettingsPane? = nil) {
        if let pane {
            SettingsNavigation.requestPane(pane)
        } else {
            UserDefaults.standard.removeObject(forKey: SettingsNavigation.requestedPaneKey)
        }
        // The Settings scene adds a menu item automatically; this opens it
        // from the toolbar gear on every supported macOS version. macOS 11/12
        // only responds to the older preferences selector.
        if NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) {
            return
        }
        NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
    }

    static func openModelsSettings() {
        openSettings(pane: .models)
        NotificationCenter.default.post(name: .openModelsSettings, object: nil)
    }

    private func exportSession(_ session: Session?) {
        guard let session else { return }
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

    private func updateDockBadge() {
        let pending = store.pendingPermissions.count + store.pendingQuestions.count
        NSApp.dockTile.badgeLabel = pending > 0 ? "\(pending)" : nil
    }

    private func chooseBinary() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = NSLocalizedString("Use This Binary", comment: "")
        panel.message = NSLocalizedString("Select the deveco CLI executable", comment: "")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        AppSettings.devecoPath = url.path
        server.start()
    }

}

/// Matches the native titlebar to the Codex-style chrome instead of letting
/// AppKit draw its lighter default dark strip above the app's own toolbar.
private struct WindowChromeConfigurator: NSViewRepresentable {
    private final class ConfiguratorView: NSView {
        weak var configuredWindow: NSWindow?
    }

    func makeNSView(context: Context) -> NSView {
        let view = ConfiguratorView(frame: .zero)
        DispatchQueue.main.async { [weak view] in self.configure(view?.window) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak view] in
            self.configure(view?.window)
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard let view = view as? ConfiguratorView, view.configuredWindow !== view.window else { return }
        view.configuredWindow = view.window
        configure(view.window)
    }

    private func configure(_ window: NSWindow?) {
        guard let window else { return }
        if let view = window.contentView as? ConfiguratorView {
            view.configuredWindow = window
        }
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarAppearsTransparent = true
        window.backgroundColor = Theme.windowChromeNSColor
        window.titlebarSeparatorStyle = .none
        // Codex has no redundant title label above its toolbar: the session
        // title lives in the sidebar/toolbar only. Hide the AppKit title
        // entirely so long prompts never repeat in this dead strip.
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.toolbar?.displayMode = .iconOnly
    }
}

/// Single strip for every server-side fault state: starting, failed, stopped,
/// or event-stream reconnecting. The Codex-style contract — always say what is
/// wrong and offer the recovery action inline.
private struct ConnectionStatusStrip: View {
    @EnvironmentObject var server: ServerManager
    @EnvironmentObject var store: SessionStore

    var body: some View {
        HStack(spacing: 10) {
            // A rejected stream is a connection state, not a one-off toast:
            // keep a Retry affordance here so dismissing the error banner
            // cannot strand the app with no way to reconnect.
            if store.streamRejected {
                Image(systemName: "bolt.horizontal.circle.fill")
                    .foregroundStyle(.orange)
                Text(NSLocalizedString("Event stream rejected", comment: ""))
                    .font(.system(size: 14, weight: .medium))
                Button(NSLocalizedString("Retry", comment: "")) { store.retryStreamConnection() }
                    .controlSize(.small)
            } else {
                switch (server.state, store.isReconnecting) {
                case (_, true):
                    ProgressView()
                        .controlSize(.small)
                    Image(systemName: "wifi.exclamationmark")
                        .foregroundStyle(.orange)
                    Text(NSLocalizedString("Connection lost — reconnecting…", comment: ""))
                        .font(.system(size: 14, weight: .medium))
                    Text(String(format: NSLocalizedString("Attempt %d", comment: ""), max(store.reconnectAttemptCount, 1)))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                case (.starting, false):
                    ProgressView()
                        .controlSize(.small)
                    Text(NSLocalizedString("Starting the deveco server…", comment: ""))
                        .font(.system(size: 14, weight: .medium))
                    Text("127.0.0.1:\(server.port)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                case (.failed, false):
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(server.failureReason?.label ?? NSLocalizedString("Server failed", comment: ""))
                            .font(.system(size: 14, weight: .semibold))
                        if let message = server.errorMessage {
                            Text(message)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Button(NSLocalizedString("Retry", comment: "")) { server.start() }
                        .controlSize(.small)
                    Button(NSLocalizedString("Show Log", comment: "")) {
                        NSWorkspace.shared.activateFileViewerSelecting([ServerManager.logFileURL])
                    }
                    .controlSize(.small)
                case (.stopped, false):
                    Image(systemName: "pause.circle")
                        .foregroundStyle(.secondary)
                    Text(NSLocalizedString("Server stopped", comment: ""))
                        .font(.system(size: 14, weight: .medium))
                    Button(NSLocalizedString("Start Server", comment: "")) { server.start() }
                        .controlSize(.small)
                case (.running, false):
                    EmptyView()
                }
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(server.state == .failed ? Theme.bannerError : Theme.bannerInfo)
        .animation(.easeInOut(duration: 0.15), value: server.state)
        .animation(.easeInOut(duration: 0.15), value: store.isReconnecting)
        .animation(.easeInOut(duration: 0.15), value: store.streamRejected)
    }
}

/// Shown when the deveco CLI cannot be found: guides the user through setup.
private struct SetupCard: View {
    var onChooseBinary: () -> Void
    var onRetry: () -> Void
    var onOpenSettings: () -> Void

    @State private var copiedCommand = false
    private static let installCommand = "npm i -g @deveco/deveco-code@stable"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(NSLocalizedString("Set up the deveco CLI", comment: ""), systemImage: "wrench.and.screwdriver")
                .font(.title3.weight(.semibold))

            Text(NSLocalizedString("The app manages a local deveco server but couldn't find the CLI on this Mac.", comment: ""))
                .font(.callout)

            VStack(alignment: .leading, spacing: 8) {
                step(1, NSLocalizedString("Install Node.js first if it isn't already — the deveco CLI runs on Node.", comment: ""))
                step(2, NSLocalizedString("Install it globally, e.g. npm i -g @deveco/deveco-code@stable", comment: ""))
                step(3, NSLocalizedString("Or point the app at an existing binary below", comment: ""))
            }

            HStack(spacing: 8) {
                Button {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(Self.installCommand, forType: .string)
                    copiedCommand = true
                    // Revert the "Copied" confirmation so the button can be used
                    // again (and doesn't stay stuck on "Copied" forever).
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        copiedCommand = false
                    }
                } label: {
                    Label(
                        copiedCommand
                            ? NSLocalizedString("Copied", comment: "install command copied")
                            : NSLocalizedString("Copy install command", comment: ""),
                        systemImage: copiedCommand ? "checkmark" : "doc.on.doc"
                    )
                }
                Button(NSLocalizedString("Choose Binary…", comment: ""), action: onChooseBinary)
                Spacer()
            }

            HStack(spacing: 8) {
                Button(NSLocalizedString("Retry", comment: ""), action: onRetry)
                    .keyboardShortcut(.defaultAction)
                Button(NSLocalizedString("Open Settings…", comment: ""), action: onOpenSettings)
                    .buttonStyle(.link)
            }
        }
        .padding(24)
        .background(Theme.chromeFill)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.3)))
        .shadow(color: .black.opacity(0.25), radius: 18, y: 6)
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(n)")
                .font(.caption.weight(.bold))
                .frame(width: 18, height: 18)
                .background(Color.accentColor.opacity(0.15))
                .clipShape(Circle())
            Text(text)
                .font(.callout)
        }
    }
}

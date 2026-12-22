import SwiftUI
import UserNotifications

private final class SendableImageBox: @unchecked Sendable {
    let image: NSImage
    init(image: NSImage) { self.image = image }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let server = ServerManager()
    /// SwiftUI creates the delegate lazily, so `App.init()` cannot reliably
    /// `attach(store:)` to the instance it will actually register. A shared
    /// reference set from `init()` is read at the point of use instead.
    private static var sharedStore: SessionStore?
    static var sharedTooling: ToolingStore?
    static var sharedProviders: ProviderStore?
    private var store: SessionStore? { Self.sharedStore }
    private var menuBarIcon: MenuBarIcon?
    /// Retained so the system memory-pressure source stays registered for the
    /// app's lifetime. Released on deinit (process exit).
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    static func registerStore(_ store: SessionStore) {
        sharedStore = store
    }

    static func registerTooling(_ tooling: ToolingStore) {
        sharedTooling = tooling
    }

    static func registerProviders(_ providers: ProviderStore) {
        sharedProviders = providers
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The delegate instance SwiftUI registers is guaranteed to exist here.
        UNUserNotificationCenter.current().delegate = self
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if let store {
            menuBarIcon = MenuBarIcon(server: server, store: store)
        }
        // Closing the window then quitting can make macOS restore a "no
        // windows" state on the next launch. This is a single-window product,
        // so always bring the main window back.
        ensureMainWindowVisible(after: 1.2)
        AppSettings.applyAppearanceOverride()
        // Some macOS versions create the process-wide URL cache before the
        // first request. Replacing it with a memory-only cache prevents
        // `Cache.db` from being read or deleted while a URLSession is alive.
        URLCache.shared = URLCache(memoryCapacity: 8 * 1024 * 1024, diskCapacity: 0, diskPath: nil)
        installMemoryPressureHandler()
        // Clicking a pasted screenshot writes it into Caches so LaunchServices
        // can open it. Clear copies from earlier launches off the main thread.
        Task.detached(priority: .utility) { AttachmentTempStore.sweep() }
        // Re-assert the bundle icon at runtime. The Dock otherwise keeps the
        // previous icon for this bundle id until a full logout/restart.
        // Read the .icns off the main thread: it is a few hundred KB and its
        // read used to sit in the middle of the first-launch critical path.
        applySelectedAppIcon()
    }

    private func ensureMainWindowVisible(after delay: TimeInterval, attempt: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            if WindowAccessor.hasVisibleWindow { return }
            if WindowAccessor.openMainWindow() { return }
            guard attempt < 3 else { return }
            self.ensureMainWindowVisible(after: 0.5, attempt: attempt + 1)
        }
    }

    private func applySelectedAppIcon() {
        let style = AppSettings.appIconStyle
        guard let url = Bundle.main.url(forResource: style.resourceName, withExtension: "icns") else { return }
        Task.detached(priority: .utility) {
            // Decode off the main actor too; only the assignment needs it.
            guard let icon = NSImage(contentsOf: url) else { return }
            let box = SendableImageBox(image: icon)
            await MainActor.run { NSApp.applicationIconImage = box.image }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        store?.flushDrafts()
        // Don't leave the deveco serve child process orphaned, unless the
        // user opted to keep it running for the next launch.
        if AppSettings.quitBehavior == .stopServer {
            server.stopForTermination()
        }
    }

    /// Releases the render caches when the system reports memory pressure. The
    /// caches (parsed markdown, highlighted code, decoded images, colorized
    /// diffs) are pure recomputable state, so dropping them mid-session is safe
    /// and costs only a re-derive for whatever is on screen next.
    private func installMemoryPressureHandler() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .global(qos: .utility)
        )
        source.setEventHandler {
            // NSCache is thread-safe, but hop to main to keep cache mutation on
            // one queue and to match how the caches are normally touched.
            DispatchQueue.main.async { purgeRenderCaches() }
        }
        source.resume()
        memoryPressureSource = source
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let newSession = NSMenuItem(
            title: NSLocalizedString("New Session", comment: ""),
            action: #selector(newSessionFromDock),
            keyEquivalent: ""
        )
        newSession.target = self
        menu.addItem(newSession)
        let quickSwitch = NSMenuItem(
            title: NSLocalizedString("Quick Switch…", comment: ""),
            action: #selector(quickSwitchFromDock),
            keyEquivalent: ""
        )
        quickSwitch.target = self
        menu.addItem(quickSwitch)
        return menu
    }

    /// Dock-icon click with no visible window must bring the single window
    /// back (or recreate it after it was closed).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { WindowAccessor.openMainWindow() }
        return true
    }

    @objc private func newSessionFromDock() {
        NSApp.activate(ignoringOtherApps: true)
        WindowAccessor.openMainWindow()
        store?.createSession()
    }

    @objc private func quickSwitchFromDock() {
        NSApp.activate(ignoringOtherApps: true)
        WindowAccessor.performInMainWindow(.openQuickSwitch)
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let sessionID = response.notification.request.content.userInfo["sessionID"] as? String
        Task { @MainActor in
            if let sessionID, !sessionID.isEmpty {
                NSApp.activate(ignoringOtherApps: true)
                WindowAccessor.openMainWindow()
                store?.select(sessionID)
            }
            completionHandler()
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // In-app generation/permission state is already visible; suppress
        // duplicate banners while the user is looking at the app.
        completionHandler([])
    }
}

/// Owns the server so the menu label stays in sync with its state.
private struct ServerCommands: Commands {
    @ObservedObject var server: ServerManager

    var body: some Commands {
        CommandMenu("Server") {
            Button(server.state == .running
                   ? NSLocalizedString("Stop Server", comment: "")
                   : NSLocalizedString("Start Server", comment: "")) {
                if server.state == .running {
                    server.stop()
                } else {
                    server.start()
                }
            }
        }
    }
}

/// Publishes SwiftUI's `openWindow` action to `WindowAccessor` so the menu-bar
/// item and the Dock can recreate the main window after it was closed.
private struct WindowOpenActionInstaller: View {
    var body: some View {
        if #available(macOS 13.0, *) {
            WindowOpenActionInstallerModern()
        } else {
            Color.clear.frame(width: 0, height: 0)
        }
    }
}

@available(macOS 13.0, *)
private struct WindowOpenActionInstallerModern: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                WindowAccessor.installOpenAction {
                    openWindow(id: "main")
                }
            }
    }
}

@main
struct DevEcoCodeDesktopApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store: SessionStore
    @StateObject private var providers: ProviderStore
    @StateObject private var tooling = ToolingStore()

    init() {
        Performance.signposter.emitEvent("App.started")
        AppSettings.registerDefaults()
        AppSettings.applyLanguageOverride()
        AppSettings.applyAppearanceOverride()
        let store = SessionStore()
        let providers = ProviderStore()
        _store = StateObject(wrappedValue: store)
        _providers = StateObject(wrappedValue: providers)
        AppDelegate.registerStore(store)
        AppDelegate.registerTooling(tooling)
        AppDelegate.registerProviders(providers)
        // The toggle requests authorization when enabled; repeat once at
        // launch for users who enabled it before granting permission.
        if AppSettings.notifyOnComplete {
            UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    var body: some Scene {
        WindowGroup(id: "main") {
            ContentView()
                .environmentObject(appDelegate.server)
                .environmentObject(store)
                .environmentObject(providers)
                .environmentObject(tooling)
                .frame(minWidth: 940, minHeight: 620)
                .background(WindowOpenActionInstaller())
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            // Single-window product: replace the default New group so
            // WindowGroup's "New Window" (⌘N) disappears. ⌘N now creates a
            // session inside the one main window.
            CommandGroup(replacing: .newItem) {
                Button(NSLocalizedString("New Session", comment: "")) {
                    WindowAccessor.openMainWindow()
                    store.createSession()
                }
                .keyboardShortcut("n", modifiers: .command)
                Button(NSLocalizedString("Next Unread Session", comment: "")) {
                    WindowAccessor.openMainWindow()
                    store.selectNextUnreadSession()
                }
                .keyboardShortcut("u", modifiers: [.command, .option])
                Button(NSLocalizedString("Quick Switch…", comment: "")) {
                    WindowAccessor.performInMainWindow(.openQuickSwitch)
                }
                .keyboardShortcut("k", modifiers: .command)
                Button(NSLocalizedString("Command Palette…", comment: "")) {
                    WindowAccessor.performInMainWindow(.openQuickSwitch)
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                Button(NSLocalizedString("Choose Project Folder…", comment: "")) { appDelegate.server.chooseFolder() }
                Divider()
                Button(NSLocalizedString("Find in Conversation", comment: "")) {
                    WindowAccessor.performInMainWindow(.openConversationSearch)
                }
                .keyboardShortcut("f", modifiers: .command)
                Button(NSLocalizedString("Toggle Sidebar", comment: "")) {
                    WindowAccessor.performInMainWindow(.toggleSidebar)
                }
                .keyboardShortcut("b", modifiers: .command)
                Button(NSLocalizedString("Scroll to Top", comment: "")) {
                    WindowAccessor.performInMainWindow(.scrollTranscriptToTop)
                }
                .keyboardShortcut(.upArrow, modifiers: .command)
                Button(NSLocalizedString("Scroll to Bottom", comment: "")) {
                    WindowAccessor.performInMainWindow(.scrollTranscriptToBottom)
                }
                .keyboardShortcut(.downArrow, modifiers: .command)
                Button(NSLocalizedString("Review File Changes", comment: "")) {
                    WindowAccessor.performInMainWindow(.openWorkPanel)
                }
                .keyboardShortcut("j", modifiers: .command)
                Button(NSLocalizedString("Export Session…", comment: "")) {
                    WindowAccessor.performInMainWindow(.exportSelectedSession)
                }
                Divider()
                Button(NSLocalizedString("Stop Generating", comment: "")) {
                    store.abort()
                }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(!store.isSending)
            }
        }
        .commands {
            ServerCommands(server: appDelegate.server)
        }

        Settings {
            SettingsView()
                .environmentObject(appDelegate.server)
                .environmentObject(store)
                .environmentObject(providers)
                .environmentObject(tooling)
        }
    }
}

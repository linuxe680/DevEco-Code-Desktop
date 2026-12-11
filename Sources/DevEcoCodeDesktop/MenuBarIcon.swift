import AppKit
import Combine

/// macOS menu-bar icon. Kept outside the SwiftUI scene so it remains visible
/// when all windows are closed and reflects the server state at a glance.
@MainActor
final class MenuBarIcon {
    private let item: NSStatusItem
    private let server: ServerManager
    private let store: SessionStore
    private var cancellables: Set<AnyCancellable> = []

    init(server: ServerManager, store: SessionStore) {
        self.server = server
        self.store = store
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        applyIcon()
        item.button?.imageScaling = .scaleProportionallyDown
        item.button?.target = self
        item.button?.action = #selector(openMainPanel)
        rebuildMenu()

        server.$state
            .combineLatest(store.$pendingPermissions, store.$pendingQuestions)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _ in self?.rebuildMenu() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .menuBarIconStyleDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.applyIcon() }
            .store(in: &cancellables)
    }

    private func applyIcon() {
        // Template SF Symbol, not the colored app icon: the system recolors it
        // for light/dark menu bars and accent settings.
        item.button?.image = AppSettings.menuBarIconStyle.image
    }

    private func rebuildMenu() {
        let menu = NSMenu()

        let session = NSMenuItem(
            title: NSLocalizedString("DevEco Code Desktop", comment: "menu bar app name"),
            action: #selector(activate),
            keyEquivalent: ""
        )
        session.target = self
        menu.addItem(session)
        menu.addItem(.separator())

        let newSession = NSMenuItem(
            title: NSLocalizedString("New Session", comment: ""),
            action: #selector(newSession),
            keyEquivalent: ""
        )
        newSession.target = self
        menu.addItem(newSession)

        let quickSwitch = NSMenuItem(
            title: NSLocalizedString("Quick Switch…", comment: ""),
            action: #selector(quickSwitch),
            keyEquivalent: ""
        )
        quickSwitch.target = self
        menu.addItem(quickSwitch)

        let startStop = NSMenuItem(
            title: server.state == .running
                ? NSLocalizedString("Stop Server", comment: "")
                : NSLocalizedString("Start Server", comment: ""),
            action: #selector(toggleServer),
            keyEquivalent: ""
        )
        startStop.target = self
        menu.addItem(startStop)

        let settings = NSMenuItem(
            title: NSLocalizedString("Settings…", comment: ""),
            action: #selector(openSettings),
            keyEquivalent: ","
        )
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())

        let quit = NSMenuItem(
            title: NSLocalizedString("Quit", comment: ""),
            action: #selector(quitApp),
            keyEquivalent: "q"
        )
        quit.target = self
        menu.addItem(quit)

        item.menu = menu
        let pending = store.pendingPermissions.count + store.pendingQuestions.count
        let title = pending == 0 ? "deveco" : "deveco (\(pending))"
        item.button?.toolTip = "\(title) — \(server.state.rawValue)"
    }

    @objc private func openMainPanel() {
        activate()
    }

    @objc private func activate() {
        NSApp.activate(ignoringOtherApps: true)
        if !WindowAccessor.openMainWindow(),
           NSApp.windows.allSatisfy({ !$0.isVisible }) {
            NSApp.sendAction(#selector(NSApplication.newWindowForTab(_:)), to: nil, from: nil)
        }
    }

    @objc private func newSession() {
        activate()
        store.createSession()
    }

    @objc private func quickSwitch() {
        NSApp.activate(ignoringOtherApps: true)
        WindowAccessor.performInMainWindow(.openQuickSwitch)
    }

    @objc private func toggleServer() {
        if server.state == .running {
            server.stop()
        } else {
            server.start()
        }
    }

    @objc private func openSettings() {
        ContentView.openSettings()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

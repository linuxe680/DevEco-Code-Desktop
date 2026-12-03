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
        // Menu-bar items must be template images: macOS tints them like the
        // system glyphs, so the cobra mark stays legible on light and dark
        // menu bars. `MenuBarIcon` is the monochrome silhouette generated from
        // the app artwork (Scripts/make-menubar-icon.swift); `isTemplate`
        // makes macOS draw it in the menu-bar colour instead of black.
        if let template = NSImage(named: NSImage.Name("MenuBarIcon")) {
            template.isTemplate = true
            template.size = NSSize(width: 18, height: 18)
            item.button?.image = template
        } else {
            // `swift run` does not load the .app resources; fall back to a
            // system glyph so the item is never blank.
            let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            let symbol = NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration)
            symbol?.isTemplate = true
            item.button?.image = symbol ?? NSImage(named: NSImage.Name("AppIcon"))
        }
        item.button?.imageScaling = .scaleProportionallyDown
        item.button?.target = self
        item.button?.action = #selector(openMainPanel)
        rebuildMenu()

        server.$state
            .combineLatest(store.$pendingPermissions, store.$pendingQuestions)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _ in self?.rebuildMenu() }
            .store(in: &cancellables)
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
        if NSApp.windows.allSatisfy({ !$0.isVisible }) {
            NSApp.sendAction(#selector(NSApplication.newWindowForTab(_:)), to: nil, from: nil)
        }
    }

    @objc private func newSession() {
        activate()
        store.createSession()
    }

    @objc private func quickSwitch() {
        activate()
        NotificationCenter.postToKeyWindow(.openQuickSwitch)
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

import AppKit
import Combine
import SwiftUI

final class ServicesAppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    override init() { super.init() }

    private var statusItem: NSStatusItem?
    private var popover: NSPopover!
    private var appState: ServicesAppState!
    private var controlServer: ControlSocketServer?
    private var mainWindowController: MainWindowController!
    private var cancellables = Set<AnyCancellable>()
    /// The style the status item currently shows; redrawn only when it changes.
    private var shownIconStyle: MenuBarIconStyle?
    /// Closes the popover on clicks in other apps and when another tic-tools
    /// menu-bar panel opens (suite handshake), like a native menu extra.
    private var panelCoordinator: MenuBarPanelCoordinator?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // One running copy: a second launch shows the first and quits.
        TicToolsSingleInstance.handOffIfAlreadyRunning()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Services.logPath = Paths.servicesLog
        appState = ServicesAppState()
        controlServer = ServicesHubCommandHandler.start(state: appState)
        mainWindowController = MainWindowController(appState: appState)
        appState.openMainWindow = { [weak self] in self?.openMainWindow() }
        appState.quitApp = { NSApp.terminate(nil) }
        // #31: the command-line tool is on by default. Link the bundled helper
        // as ~/.local/bin/services-hub where that path is free (or a broken
        // link of ours), unless the user removed it. Off the main thread, and
        // a failure never stops the launch.
        let link = CLILink.forThisApp()
        DispatchQueue.global(qos: .utility).async {
            if case .failed = link.ensureAtLaunch() {
                Diagnostics.log("Command-line link not created; see Settings › Agents.", to: Paths.servicesLog)
            }
        }

        installMainMenu()

        popover = NSPopover()
        popover.contentSize = NSSize(width: 320, height: 360)
        popover.behavior = .transient
        // Keep toggles synchronous like Snippet Bar's native MenuBarExtra:
        // an animated close leaves isShown true and loses the next open click.
        popover.animates = false
        popover.delegate = self
        panelCoordinator = MenuBarPanelCoordinator { [weak self] in
            guard let popover = self?.popover, popover.isShown else { return }
            popover.performClose(nil)
        }
        popover.contentViewController = NSHostingController(
            rootView: ServicesPopover().environmentObject(appState)
        )

        // Presence never decides whether a window is open. An explicit launch
        // (Finder/Spotlight/CLI) opens it even when both icons are hidden.
        applyPresence(appState.presence, atLaunch: true)
        observeState()
        // Login launches remain quiet; ordinary launches show the full app.
        let loginLaunch = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: 0x70726f70)?.enumCodeValue == 0x6c676974 // prop / lgit
        if !loginLaunch { openMainWindow() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        controlServer?.stop()
    }

    /// Clicking the Dock icon or re-opening the app (Finder, Spotlight, `open`)
    /// brings the main window forward, even when both presence switches are off.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openMainWindow()
        return false
    }

    private func observeState() {
        // The icon is static: it follows the theme and the colour switch
        // (both in UserDefaults, both switch live), never service status.
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: UserDefaults.standard)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshIcon() }
            .store(in: &cancellables)

        // A Retro row menu is its own small window: keep the transient popover
        // open while it is up so choosing an action does not dismiss both.
        NotificationCenter.default.publisher(for: RetroMenuPanelController.didOpen)
            .sink { [weak self] _ in self?.popover.behavior = .applicationDefined }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: RetroMenuPanelController.didClose)
            .sink { [weak self] _ in self?.popover.behavior = .transient }
            .store(in: &cancellables)

        // The click monitor misses ⌘-Tab, focus taken by another app and
        // sleep: the popover also closes when the app stops being active
        // and on wake.
        NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.closePopoverIfShown() }
            .store(in: &cancellables)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.closePopoverIfShown() }
            .store(in: &cancellables)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                let activated = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
                if activated != Bundle.main.bundleIdentifier { self?.closePopoverIfShown() }
            }
            .store(in: &cancellables)

        appState.$presence
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] presence in
                self?.applyPresence(presence, atLaunch: false)
            }
            .store(in: &cancellables)
    }

    /// Show in Dock: `.regular` at all times, else `.accessory`. Show in menu
    /// bar: the status item is installed, else removed (the app keeps
    /// running). Neither switch opens or closes the dashboard window.
    private func applyPresence(_ presence: AppPresence, atLaunch: Bool) {
        if presence.showInMenuBar {
            installStatusItem()
        } else {
            if popover.isShown { popover.performClose(nil) }
            if let item = statusItem {
                NSStatusBar.system.removeStatusItem(item)
                statusItem = nil
            }
        }
        let policy: NSApplication.ActivationPolicy = presence.showInDock ? .regular : .accessory
        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
            // Leaving `.regular` deactivates the app and drops its window
            // behind others; the switch was flipped in that window, so bring
            // it back to the front.
            if !atLaunch, mainWindowController.isVisible {
                DispatchQueue.main.async { [weak self] in self?.mainWindowController.show() }
            }
        }
    }

    private func installStatusItem() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.imagePosition = .imageOnly
            button.action = #selector(togglePopover)
            button.target = self
        }
        statusItem = item
        shownIconStyle = nil
        refreshIcon()
    }

    /// Standard: the template glyph, scaled like any status item. Retro: the
    /// pixel sprite at its exact size (no resampling), coloured or template.
    private func refreshIcon() {
        let style = MenuBarIconStyle.resolve(defaults: .standard)
        guard style != shownIconStyle, let button = statusItem?.button else { return }
        shownIconStyle = style
        button.image = MenuBarIcon.image(style)
        button.imageScaling = style.theme.isRetro ? .scaleNone : .scaleProportionallyDown
        button.contentTintColor = nil
    }

    /// A transient popover closes on the mouse-down over our own icon; the
    /// button action that follows must not reopen it (dropped click).
    private var lastPopoverClose = Date.distantPast

    @objc private func togglePopover() {
        if !popover.isShown, Date().timeIntervalSince(lastPopoverClose) < 0.25 { return }
        if popover.isShown {
            popover.performClose(nil)
        } else if let button = statusItem?.button {
            // 1.3.11 (owner report: clicks lagged or did nothing after long
            // uptime/wake): show the popover first; the manifest re-read,
            // probes and the background scan (#28) run on the next turn so a
            // slow file never holds the click. The last results show meanwhile.
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.popover.isShown else { return }
                self.popover.contentViewController?.view.window?.makeKey()
                self.appState.surfaceOpened(.popover)
                self.appState.refreshLoginItemStatus()
            }
        }
    }

    // MARK: - NSPopoverDelegate

    func popoverDidShow(_ notification: Notification) { panelCoordinator?.panelDidOpen() }

    /// Every close path (transient click, toggle, coordinator, Dashboard
    /// button) lands here, so the global monitor never outlives the popover.
    /// A Retro row menu left open would keep the popover `.applicationDefined`
    /// (never dismissed by outside clicks), so closing resets both.
    func popoverDidClose(_ notification: Notification) {
        lastPopoverClose = Date()
        appState.surfaceClosed(.popover)
        RetroMenuPanelController.shared.close()
        popover.behavior = .transient
        panelCoordinator?.panelDidClose()
    }

    private func closePopoverIfShown() {
        if popover.isShown { popover.performClose(nil) }
    }

    @objc private func openSettings() {
        if popover.isShown { popover.performClose(nil) }
        appState.openSettings()
    }

    @objc private func openMainWindow() {
        if popover.isShown { popover.performClose(nil) }
        mainWindowController.show()
    }

    /// A real (invisible in accessory mode, but still key-equivalent-routing)
    /// main menu: Edit so Cmd+V/C/X/A reach focused TextFields, Window so
    /// Cmd+W/Cmd+M work on the main window, and the app menu for Settings/Quit.
    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: String(localized: "About Services Hub"),
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        let settingsItem = NSMenuItem(title: String(localized: "Settings…"), action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "Quit Services Hub"),
                        action: #selector(NSApplication.terminate(_:)),
                        keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: String(localized: "Edit"))
        editMenu.addItem(withTitle: String(localized: "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: String(localized: "Redo"), action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: String(localized: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: String(localized: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: String(localized: "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // #28 phase 2: Automatic | Manual (also in Settings › Discovery).
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: String(localized: "View"))
        let automaticItem = NSMenuItem(title: String(localized: "Automatic"), action: #selector(showAutomatic), keyEquivalent: "1")
        automaticItem.target = self
        viewMenu.addItem(automaticItem)
        let manualItem = NSMenuItem(title: String(localized: "Manual"), action: #selector(showManual), keyEquivalent: "2")
        manualItem.target = self
        viewMenu.addItem(manualItem)
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: String(localized: "Window"))
        let openWindowItem = NSMenuItem(title: "Services Hub", action: #selector(openMainWindow), keyEquivalent: "0")
        openWindowItem.target = self
        windowMenu.addItem(openWindowItem)
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: String(localized: "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: String(localized: "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    @objc private func showAutomatic() { appState.setViewModeShowingErrors(.automatic) }
    @objc private func showManual() { appState.setViewModeShowingErrors(.manual) }
}

extension ServicesAppDelegate: NSMenuItemValidation {
    /// The View menu ticks the current mode; Manual is off while the list
    /// file is refused. Every other item this delegate targets stays enabled.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(showAutomatic):
            menuItem.state = appState.viewMode == .automatic ? .on : .off
        case #selector(showManual):
            menuItem.state = appState.viewMode == .manual ? .on : .off
            return !appState.myListRefused
        default: break
        }
        return true
    }
}

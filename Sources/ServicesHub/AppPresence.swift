import Foundation

/// Where Services Hub shows itself: the Dock, the menu bar, or both — the
/// suite's shared rule (Settings › Appearance, "Show in Dock" / "Show in menu bar").
///
/// - Both switches are independent, including both off (CLI/macros only).
///   Finder/Spotlight or `services-hub open` can always restore the window.
/// - New installs: menu bar on, Dock off (the quiet accessory app).
/// - Before 1.3.3 there was one switch, `ui.showMenuBarIcon`: on meant the
///   menu-bar icon without a Dock icon, off meant a Dock app without the icon.
///   `load` carries that choice into the two settings once, so nothing changes
///   on update, then drops the old key.
///
/// Dock on = `.regular` activation policy at all times; Dock off = `.accessory`.
/// Pure Foundation (no AppKit) so the rule is unit-tested on its own.
struct AppPresence: Equatable {
    static let showInDockKey = "ui.showInDock"
    static let showInMenuBarKey = "ui.showInMenuBar"
    /// The single pre-1.3.3 switch (on = menu-bar icon, off = Dock only).
    static let legacyShowMenuBarIconKey = "ui.showMenuBarIcon"

    static let newInstall = AppPresence(showInDock: false, showInMenuBar: true)

    private(set) var showInDock: Bool
    private(set) var showInMenuBar: Bool

    /// Preserve all four visibility combinations, including both off.
    init(showInDock: Bool, showInMenuBar: Bool) {
        self.showInDock = showInDock
        self.showInMenuBar = showInMenuBar
    }

    /// Changes only the Dock preference.
    func settingShowInDock(_ on: Bool) -> AppPresence {
        var next = self
        next.showInDock = on
        return next
    }

    /// Changes only the menu-bar preference.
    func settingShowInMenuBar(_ on: Bool) -> AppPresence {
        var next = self
        next.showInMenuBar = on
        return next
    }

    /// Reads the two settings, migrating the legacy switch when present.
    /// Missing or non-Bool values fall back to the new-install defaults.
    /// Writes back only for legacy migration; both-off is not a repair case.
    static func load(from defaults: UserDefaults) -> AppPresence {
        let dock = defaults.object(forKey: showInDockKey) as? Bool
        let menuBar = defaults.object(forKey: showInMenuBarKey) as? Bool
        let legacyStored = defaults.object(forKey: legacyShowMenuBarIconKey) != nil
        let legacy = defaults.object(forKey: legacyShowMenuBarIconKey) as? Bool
        let presence = AppPresence(
            showInDock: dock ?? legacy.map { !$0 } ?? newInstall.showInDock,
            showInMenuBar: menuBar ?? legacy ?? newInstall.showInMenuBar)
        if legacyStored {
            presence.save(to: defaults)
            defaults.set(nil, forKey: legacyShowMenuBarIconKey)
        }
        return presence
    }

    func save(to defaults: UserDefaults) {
        defaults.set(showInDock, forKey: Self.showInDockKey)
        defaults.set(showInMenuBar, forKey: Self.showInMenuBarKey)
    }
}

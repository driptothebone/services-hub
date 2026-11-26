import Foundation

/// External tool + config paths used by Services Hub. The personal/built-in
/// service paths were removed when the app became a general, manifest-only product
/// — every service is now user-defined via a JSON manifest (see
/// ServiceManifest.swift). Update paths here, not inline.
enum Paths {
    static let home = WidgetSharedStore.homeDirectoryURL.path

    // Pluggable services — user-droppable JSON manifests. `available` is a holding
    // area; manifests in `enabled` are loaded and get a toggle. Created 0700 on
    // first run by ManifestStore.
    static let pluginsRoot = "\(home)/.config/services-hub"
    static let pluginsAvailable = "\(pluginsRoot)/services-available"
    static let pluginsEnabled = "\(pluginsRoot)/services-enabled"
    /// Manual mode's folders and picks (#28 phase 2); see `MyListStore`.
    static let myListFile = "\(pluginsRoot)/my-list.json"
    static var controlSocket: String {
        ProcessInfo.processInfo.environment["SERVICES_HUB_CONTROL_SOCKET"]
            ?? "\(pluginsRoot)/control/control.sock"
    }

    // (The widget status snapshot path lives in WidgetSharedStore.swift, which is
    // shared with the widget target and stays dependency-free.)

    // Owner-private runtime files. Never adopt legacy globally writable /tmp PID
    // records; healthcheck discovery observes but never grants stop authority.
    static let runtimeDirectory = "\(pluginsRoot)/runtime"
    static let diagnosticLog = "\(runtimeDirectory)/services-hub.log"
    static let servicesLog = "\(runtimeDirectory)/services-hub-services.log"

    /// Stock Hermes' home (#27): `hermes-profile` checks read its
    /// `gateway_state.json` unless a manifest names another `hermes_home`.
    static let hermesHome = "\(home)/.hermes"

    // System tools (used by the generic manifest runtime)
    static let systemPython = "/usr/bin/python3"
    static let pgrep = "/usr/bin/pgrep"
    static let lsof = "/usr/sbin/lsof"
}

import AppKit
import SwiftUI

// Headless render harness for Services Hub's real views (dashboard, Settings,
// popover, Add/Edit form, discovery sheet) with synthetic fixture state only.
// It never starts, stops or observes a service: the app state is built with
// no-op start/stop closures and monitors disabled, and rows are fixtures.
//
// Built and run by scripts/render-theme-shots.sh. Compiled with -D THEMED once
// the app adopts TicToolsTheme (the same file also renders the pre-theme base).
//
// Usage: theme-shots <output-dir> <prefix> <font.ttf|->

let arguments = CommandLine.arguments
guard arguments.count >= 4 else {
    FileHandle.standardError.write("usage: theme-shots <output-dir> <prefix> <font.ttf|->\n".data(using: .utf8)!)
    exit(2)
}
let outputDirectory = arguments[1]
let prefix = arguments[2]
#if THEMED
if arguments[3] != "-" { _ = TicToolsPixelFont.register(at: URL(fileURLWithPath: arguments[3])) }
#endif

enum Look: String, CaseIterable {
    case retro, standardLight = "standard-light", standardDark = "standard-dark"
    var appearance: NSAppearance? { self == .standardLight ? NSAppearance(named: .aqua) : NSAppearance(named: .darkAqua) }
    #if THEMED
    var theme: VisualTheme { self == .retro ? .retro : .standard }
    #endif
}

// MARK: - Fixtures

func manifest(_ json: String) -> ServiceManifest {
    try! JSONDecoder().decode(ServiceManifest.self, from: json.data(using: .utf8)!)
}

func row(_ m: ServiceManifest, running: Bool = false, wanted: Bool = false, fault: String? = nil,
         notice: String? = nil, pending: Bool = false, trusted: Bool = true) -> ManagedServiceState {
    var control = CooperativeServiceState(running: running)
    if pending { control.requestToggle() }
    return ManagedServiceState(manifest: m, sourcePath: "/tmp/fixture/\(m.id).json", contentHash: "fixture",
                               filesystemIdentity: "fixture:\(m.id)", control: control, wanted: wanted,
                               actionNotice: notice, fault: fault, trusted: trusted)
}

func fixtureRows() -> [ManagedServiceState] {
    let web = manifest(#"""
    {"schema_version":1,"id":"com.example.docs-site","name":"Docs Site","category":"Servers",
     "command":"/usr/bin/python3","args":["-m","http.server","8000"],"mode":"supervised",
     "healthcheck":{"type":"http","url":"http://127.0.0.1:8000/"}}
    """#)
    let api = manifest(#"""
    {"schema_version":1,"id":"com.example.api","name":"Local API","category":"Servers",
     "command":"/usr/local/bin/example-api","args":["--port","9300"],"mode":"supervised",
     "healthcheck":{"type":"tcp","host":"127.0.0.1","port":9300}}
    """#)
    let preview = manifest(#"""
    {"schema_version":1,"id":"com.example.preview","name":"Preview Server","category":"Servers",
     "command":"/usr/local/bin/example-preview","args":[],"mode":"cooperative",
     "healthcheck":{"type":"tcp","host":"127.0.0.1","port":9400}}
    """#)
    let bot = manifest(#"""
    {"schema_version":1,"id":"com.example.reminder-bot","name":"Reminder Bot","category":"Telegram Bots",
     "command":"/usr/local/bin/example-bot","args":[],"mode":"supervised",
     "healthcheck":{"type":"pgrep","patterns":["example-bot"]}}
    """#)
    let sync = manifest(#"""
    {"schema_version":1,"id":"com.example.sync","name":"Folder Sync","category":"Processes",
     "command":"/usr/local/bin/example-sync","args":["--watch"],"mode":"supervised",
     "healthcheck":{"type":"pgrep","patterns":["example-sync"]}}
    """#)
    let backup = manifest(#"""
    {"schema_version":1,"id":"com.example.backup","name":"Nightly Backup","category":"Processes",
     "command":"/usr/local/bin/example-backup","args":["--daemon"],"mode":"supervised",
     "healthcheck":{"type":"pidfile","path":"/tmp/example-backup.pid"}}
    """#)
    #if CURATION
    let dashboard = manifest(#"""
    {"schema_version":1,"id":"scan.port-7777-visualizer","name":"Visualizer","category":"Servers",
     "observe":{"process":"Visualizer"},"mode":"cooperative",
     "healthcheck":{"type":"tcp","host":"127.0.0.1","port":7777}}
    """#)
    let gateway = manifest(#"""
    {"schema_version":1,"id":"scan.job-ai-hermes-gateway-example","name":"ai.hermes.gateway-example","category":"Hermes Gateways",
     "launchd":{"label":"ai.hermes.gateway-example"},"mode":"cooperative","healthcheck":{"type":"launchd"}}
    """#)
    let hiddenRow = manifest(#"""
    {"schema_version":1,"id":"scan.port-53-limactl","name":"limactl","category":"Servers",
     "observe":{"process":"limactl"},"healthcheck":{"type":"tcp","host":"127.0.0.1","port":53}}
    """#)
    let renamed = row(gateway, running: true)
    let hidden = row(hiddenRow, running: true)
    #endif
    var rows = [
        row(web, running: true, wanted: true),
        row(api, wanted: true, fault: "Exited with status 1: address already in use"),
        row(preview, pending: true),
        row(bot, running: true, wanted: true),
        row(sync),
        row(backup, trusted: false),
    ]
    #if CURATION
    rows.insert(row(dashboard, running: true), at: 3)
    rows.append(renamed)
    rows.append(hidden)
    #endif
    return rows
}

#if CURATION
func fixtureDiscovery() -> [DiscoveredService] {
    func tcp(_ address: String, _ port: Int) -> DiscoveredEndpoint { DiscoveredEndpoint(proto: "tcp", address: address, port: port) }
    func udp(_ address: String, _ port: Int) -> DiscoveredEndpoint { DiscoveredEndpoint(proto: "udp", address: address, port: port) }
    func item(_ key: String, _ name: String, _ group: DiscoveryGroup, system: Bool = false, _ endpoints: [DiscoveredEndpoint] = [],
              pid: Int? = nil, process: String? = nil, app: String? = nil, label: String? = nil) -> DiscoveredService {
        DiscoveredService(id: key, name: name, source: endpoints.isEmpty ? "launchd job" : "Listening port",
                          classification: system ? .protectedSystem : .observationOnly, reason: "fixture",
                          group: group, system: system, endpoints: endpoints, pid: pid, process: process, app: app, launchdLabel: label)
    }
    return [
        item("port-5173-node", "node", .web, [tcp("127.0.0.1", 5173)], pid: 48211, process: "node"),
        item("port-8000-python3", "python3", .web, [tcp("127.0.0.1", 8000)], pid: 48120, process: "python3"),
        item("port-8080-python3-11", "python3.11", .web, [tcp("*", 8080), tcp("::1", 8080)], pid: 51002, process: "python3.11"),
        item("port-8090-fabric", "fabric", .web, [tcp("127.0.0.1", 8090)], pid: 50110, process: "fabric"),
        item("port-9100-preview", "Preview", .web, [tcp("127.0.0.1", 9100)], pid: 50990, process: "Preview Server", app: "Preview Server"),
        item("job-ai-hermes-gateway-demo", "ai.hermes.gateway-demo", .bots, [tcp("127.0.0.1", 8642)], pid: 3310, process: "python3", label: "ai.hermes.gateway-demo"),
        item("job-org-example-telegram-bot-api", "org.example.telegram-bot-api", .bots, [tcp("127.0.0.1", 8081)], pid: 3402, process: "telegram-bot-api", label: "org.example.telegram-bot-api"),
        item("job-org-example-reminder-bot", "org.example.reminder-bot", .bots, pid: 3511, process: "python3", label: "org.example.reminder-bot"),
        item("job-homebrew-mxcl-postgresql", "postgresql (Homebrew)", .other, [tcp("127.0.0.1", 5432)], pid: 812, process: "postgres", label: "homebrew.mxcl.postgresql"),
        item("udp-21027-syncthing", "syncthing", .other, [udp("*", 21027)], pid: 920, process: "syncthing"),
        item("port-53-limactl", "limactl", .web, [tcp("*", 53)], pid: 700, process: "limactl"),
        item("port-7000-controlcenter", "ControlCenter", .web, system: true, [tcp("*", 7000), tcp("*", 5000)], pid: 640, process: "ControlCenter", app: "ControlCenter"),
        item("port-49152-rapportd", "rapportd", .other, system: true, [tcp("*", 49152), udp("*", 5353)], pid: 611, process: "rapportd"),
        item("job-com-apple-metadata-mds", "com.apple.metadata.mds", .other, system: true, pid: 111, process: "mds", label: "com.apple.metadata.mds"),
    ]
}
#else
func fixtureDiscovery() -> [DiscoveredService] {
    [
        DiscoveredService(id: "d1", name: "Example web preview", source: "Listening on 127.0.0.1:5173",
                          classification: .potentiallyImportable, reason: "A user process listening on loopback."),
        DiscoveredService(id: "d2", name: "com.example.agent", source: "User LaunchAgent",
                          classification: .observationOnly, reason: "Owned by launchd; can be observed cooperatively."),
        DiscoveredService(id: "d3", name: "com.apple.example", source: "System LaunchAgent",
                          classification: .protectedSystem, reason: "Apple system job; never managed."),
    ]
}
#endif

// MARK: - Rendering

@MainActor
func render<V: View>(_ view: V, look: Look, size: CGSize, name: String) {
    let defaults = ShotDefaults()
    #if THEMED
    defaults.set(look.theme.rawValue, forKey: VisualTheme.defaultsKey)
    defaults.set(true, forKey: ThemePreferences.sweepDefaultsKey)
    let root = view
        .defaultAppStorage(defaults)
        .environment(\.displayScale, 2)
        .environment(\.ticToolsSweepPreviewProgress, 0.3)
        .frame(width: size.width, height: size.height)
        .background(Color(nsColor: .windowBackgroundColor))
    #else
    let root = view
        .defaultAppStorage(defaults)
        .environment(\.displayScale, 2)
        .frame(width: size.width, height: size.height)
        .background(Color(nsColor: .windowBackgroundColor))
    #endif
    let host = NSHostingView(rootView: root)
    host.appearance = look.appearance
    host.frame = NSRect(origin: .zero, size: size)
    // Window-less, like the kit's render tool: AppKit then draws controls in
    // their active state (an offscreen window is never key, so its switches
    // and prominent buttons would render untinted grey).
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.6))
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    let scale = 2
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale,
                                     pixelsHigh: Int(size.height) * scale, bitsPerSample: 8, samplesPerPixel: 4,
                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { return }
    rep.size = size
    host.cacheDisplay(in: host.bounds, to: rep)
    let path = (outputDirectory as NSString).appendingPathComponent("\(prefix)-\(name)-\(look.rawValue).png")
    try? FileManager.default.createDirectory(atPath: outputDirectory, withIntermediateDirectories: true)
    if let data = rep.representation(using: .png, properties: [:]) {
        try? data.write(to: URL(fileURLWithPath: path))
        print("wrote \(path)")
    }
}

@MainActor
func run() {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let defaults = ShotDefaults()
    let state = ServicesAppState(defaults: defaults, startService: { _ in }, stopService: { _ in },
                                 monitorsEnabled: false)
    state.managed = fixtureRows()
    state.launchAtLogin = false
    state.discoveryResults = fixtureDiscovery()
    #if CURATION
    state.rename(.scan("port-8080-python3-11"), to: "Open WebUI")
    state.setHidden(.scan("port-53-limactl"), true)
    state.rename(.item("scan.job-ai-hermes-gateway-example"), to: "Example gateway")
    state.setHidden(.item("scan.port-53-limactl"), true)
    #endif
    #if THEMED
    let looks: [Look] = [.retro, .standardLight, .standardDark]
    #else
    let looks: [Look] = [.standardLight, .standardDark]
    #endif
    for look in looks {
        state.dashboardShowsSettings = false
        render(MainWindowView().environmentObject(state), look: look, size: CGSize(width: 520, height: 500), name: "dashboard")
        state.dashboardShowsSettings = true
        render(MainWindowView().environmentObject(state), look: look, size: CGSize(width: 520, height: 500), name: "settings")
        #if CURATION
        for page in SettingsPage.allCases where page != .display {
            state.settingsPage = page
            render(MainWindowView().environmentObject(state), look: look, size: CGSize(width: 520, height: 500), name: "settings-\(page.rawValue)")
        }
        state.settingsPage = .display
        #endif
        state.dashboardShowsSettings = false
        render(ServicesPopover().environmentObject(state), look: look, size: CGSize(width: 320, height: 620), name: "popover")
        let form = ServiceFormModel()
        form.apply(.webServer)
        render(ServiceFormView(model: form).environmentObject(state), look: look, size: CGSize(width: 480, height: 600), name: "form")
        #if THEMED
        let edit = ServiceFormModel()
        edit.apply(.telegramBot)
        edit.mode = .supervised
        edit.cwd = "~/projects/example-bot"
        edit.healthType = .pgrep
        render(ServiceFormView(model: edit, sheetHeight: 1500).environmentObject(state), look: look,
               size: CGSize(width: 480, height: 1500), name: "form-full")
        #endif
        #if CURATION
        render(ServiceDiscoverySheet().environmentObject(state), look: look, size: CGSize(width: 680, height: 600), name: "discovery")
        state.showSystemDiscovery = true
        render(ServiceDiscoverySheet().environmentObject(state), look: look, size: CGSize(width: 680, height: 600), name: "discovery-system")
        state.showSystemDiscovery = false
        if look == .retro {
            render(RowMenuPreview().environmentObject(state), look: look, size: CGSize(width: 520, height: 300), name: "row-menu")
        }
        #else
        render(ServiceDiscoverySheet().environmentObject(state), look: look, size: CGSize(width: 640, height: 520), name: "discovery")
        #endif
        let rows = state.managed
        state.managed = []
        render(MainWindowView().environmentObject(state), look: look, size: CGSize(width: 620, height: 480), name: "dashboard-empty")
        state.managed = rows
    }
}

#if CURATION
/// The Retro row "…" menu as it opens under a dashboard row (the live menu is
/// its own small window; this composes the same panel view in place).
struct RowMenuPreview: View {
    @EnvironmentObject var appState: ServicesAppState
    var body: some View {
        let items: [RowMenuItem] = [
            RowMenuItem(id: 1, title: String(localized: "Edit…")), RowMenuItem(id: 2, title: String(localized: "Duplicate")),
            RowMenuItem(id: 3, title: String(localized: "Reveal Manifest")), RowMenuItem(id: 4, title: String(localized: "View Log")), .divider(5),
            RowMenuItem(id: 6, title: String(localized: "Rename…")), RowMenuItem(id: 7, title: String(localized: "Hide")), .divider(8),
            RowMenuItem(id: 9, title: String(localized: "Request Start"), enabled: false), RowMenuItem(id: 10, title: String(localized: "Request Stop")), .divider(11),
            RowMenuItem(id: 12, title: String(localized: "Delete…"), destructive: true),
        ]
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                StatusIndicator(.good).padding(.top, 4)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Docs Site").font(.subheadline)
                    Text(String(localized: "Running · \("http · http://127.0.0.1:8000/")")).font(.caption2).foregroundStyle(CRTPalette.dim)
                }
                Spacer()
                RowActionMenu(accessibilityLabel: String(localized: "Actions for \("Docs Site")"), items: items)
                    .overlay(alignment: .topTrailing) {
                        RetroMenuPanel(items: items, brand: .servicesHub, highlighted: 6)
                            .offset(y: 22)
                            .fixedSize()
                    }
            }
            Spacer()
        }
        .padding(16)
        .themedCard(padding: 14)
        .padding(20)
        .themeRoot(brand: .servicesHub)
    }
}
#endif

MainActor.assumeIsolated { run() }

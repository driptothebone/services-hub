import AppKit
import SwiftUI

/// NSHostingController updates AppKit's minimum during layout; keep the
/// suite's 520×400 content floor even when a page has a smaller fitting size.
private final class DashboardWindow: NSWindow {
    override var contentMinSize: NSSize {
        get { super.contentMinSize }
        set {
            super.contentMinSize = NSSize(width: max(newValue.width, 520),
                                          height: max(newValue.height, 400))
        }
    }

    override var minSize: NSSize {
        get { super.minSize }
        set {
            let floor = frameRect(forContentRect: NSRect(x: 0, y: 0, width: 520, height: 400)).size
            super.minSize = NSSize(width: max(newValue.width, floor.width),
                                   height: max(newValue.height, floor.height))
        }
    }
}

/// Owns the full dashboard, authoring sheets and Settings in one window.
/// The menu-bar popover is an independent optional quick-toggle layer.
final class MainWindowController {
    private var window: NSWindow?
    private let appState: ServicesAppState
    private var observers: [NSObjectProtocol] = []

    init(appState: ServicesAppState) { self.appState = appState }

    var isVisible: Bool { window?.isVisible ?? false }

    /// The dashboard window, shared with the render harness so screenshots
    /// show the real configuration. `appStorage` swaps the defaults suite.
    static func makeWindow(appState: ServicesAppState, appStorage: UserDefaults? = nil) -> NSWindow {
        let root = MainWindowView().environmentObject(appState)
        let hosting: NSViewController = appStorage.map { NSHostingController(rootView: root.defaultAppStorage($0)) }
            ?? NSHostingController(rootView: root)
        let win = DashboardWindow(contentViewController: hosting)
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.title = "Services Hub"
        win.isReleasedWhenClosed = false
        win.setContentSize(NSSize(width: 520, height: 500))
        win.contentMinSize = NSSize(width: 520, height: 400)
        return win
    }

    func show() {
        if window == nil {
            let win = Self.makeWindow(appState: appState)
            win.center()
            // Restores any previously saved frame over the centered default.
            // Keep scratch launches from reading/writing the user's saved frame.
            if ProcessInfo.processInfo.environment["SERVICES_HUB_HOME_DIRECTORY"] == nil {
                win.setFrameAutosaveName("ServicesHubMainWindow")
            }
            window = win
            observe(win)
        }
        // A minimised window, or one left on another Space, made Dashboard
        // look like it did nothing: restore it and bring it to this Space.
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.collectionBehavior.insert(.moveToActiveSpace)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
        // Show first; the manifest re-read, status pass and background scan
        // run on the next turn (#28: the last results are shown meanwhile).
        DispatchQueue.main.async { [appState] in
            appState.surfaceOpened(.window)
            appState.refreshLoginItemStatus()
        }
    }

    /// Closing or minimising the window lets the app go idle (#28).
    private func observe(_ win: NSWindow) {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSWindow.willCloseNotification, object: win, queue: .main) { [appState] _ in
                appState.surfaceClosed(.window)
            },
            center.addObserver(forName: NSWindow.didMiniaturizeNotification, object: win, queue: .main) { [appState] _ in
                appState.surfaceClosed(.window)
            },
            center.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: win, queue: .main) { [appState] _ in
                appState.surfaceOpened(.window)
            },
        ]
    }
}

/// Dashboard layout: header with a live running summary and a gear that flips
/// between the service cards and the in-window Settings pane. Themed by the
/// tic-tools kit (`themeRoot`): Retro CRT by default, Standard opt-in.
struct MainWindowView: View {
    @EnvironmentObject var appState: ServicesAppState
    @AppStorage(VisualTheme.defaultsKey) private var theme: VisualTheme = .defaultTheme

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if appState.dashboardShowsSettings {
                DashboardSettingsView()
            } else {
                ScrollView {
                    ServicesSection()
                        .padding(20)
                        .frame(maxWidth: 680)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        // The NSWindow owns the minimum height. A SwiftUI minimum here is
        // added to Retro's title-bar safe area, silently making 400 become 432.
        .frame(minWidth: 520)
        .sheet(isPresented: $appState.presentingForm) {
            if let model = appState.formModel {
                ServiceFormView(model: model).environmentObject(appState)
            }
        }
        .sheet(isPresented: $appState.presentingDiscovery) {
            ServiceDiscoverySheet().environmentObject(appState)
        }
        .themeRoot(brand: .servicesHub)
        .background(ServicesHubWindowChrome(theme: theme))
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                ThemedBrandHeader(brand: .servicesHub) { TicToolsPixelLogo() }
                Text(appState.dashboardShowsSettings ? String(localized: "Settings") : summary)
                    .themedText(.caption)
            }
            Spacer()
            RefreshControl()
            Button("Scan for Services") { appState.presentingDiscovery = true }
                .buttonStyle(.themed)
                .opaqueCRTButton()
                .controlSize(.small)
            TicToolsSettingsButton(selected: appState.dashboardShowsSettings,
                                   help: appState.dashboardShowsSettings ? String(localized: "Back to services") : String(localized: "Settings")) {
                appState.dashboardShowsSettings.toggle()
                if appState.dashboardShowsSettings { appState.refreshLoginItemStatus() }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var summary: String {
        let total = appState.managed.count
        let running = appState.managed.filter(\.running).count
        return String(localized: "\(running) of \(total) running")
    }
}

/// Retro window chrome, identical to Visualizer's dashboard window (a SwiftUI
/// `Window` scene under `VisualizerWindowChrome`): full-size content under a
/// transparent title bar, no title text, no separator, the CRT floor as the
/// window colour and the dark appearance for the frame and traffic lights.
/// Standard keeps the system title bar exactly as before (the kit's
/// `ThemedWindowChrome` behaviour). The window keeps its title for the Window
/// menu, Mission Control and VoiceOver.
struct ServicesHubWindowChrome: NSViewRepresentable {
    let theme: VisualTheme

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        apply(to: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) { apply(to: nsView) }

    private func apply(to view: NSView) {
        let retro = theme.isRetro
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            if retro {
                window.styleMask.insert(.fullSizeContentView)
            } else {
                window.styleMask.remove(.fullSizeContentView)
            }
            window.titlebarAppearsTransparent = retro
            window.titleVisibility = retro ? .hidden : .visible
            window.titlebarSeparatorStyle = retro ? .none : .automatic
            window.backgroundColor = retro ? NSColor(CRTPalette.floor) : .windowBackgroundColor
            window.appearance = retro ? NSAppearance(named: .darkAqua) : nil
        }
    }
}

/// The Settings pane shown inside the dashboard (there is no settings window).
struct DashboardSettingsView: View {
    @EnvironmentObject var appState: ServicesAppState

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            directory
                .frame(width: 166, alignment: .top)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(appState.settingsPage.title)
                        .themedText(.heading, standard: .headline)
                        .foregroundStyle(.primary)
                    page(appState.settingsPage)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .frame(maxWidth: 560, alignment: .topLeading)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .safeAreaInset(edge: .bottom, alignment: .leading) {
            Text("Version \(appVersion)")
                .themedText(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
        }
    }

    /// Every row is a full-width button; the open page is highlighted (the
    /// kit's list row: Retro accent wash + 2pt bar, Standard accent fill).
    private var directory: some View {
        VStack(spacing: 2) {
            ForEach(SettingsPage.allCases) { page in
                let selected = page == appState.settingsPage
                Button {
                    appState.settingsPage = page
                } label: {
                    ThemedListRow(page.title, isSelected: selected) {
                        Image(systemName: page.icon)
                            .font(.callout)
                            .frame(width: 18)
                    } trailing: {
                        EmptyView()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .opaqueCRTButton()
                .help(page.detail)
                .accessibilityLabel(page.title)
                .accessibilityHint(page.detail)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func page(_ page: SettingsPage) -> some View {
        switch page {
        case .display: DisplaySettingsPage()
        case .discovery: DiscoverySettingsPage()
        case .machines: MachinesSettingsPage()
        case .agents: AgentSettingsPage()
        case .general: GeneralSettingsPage()
        case .about: AboutSettingsPage()
        }
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? String(localized: "unavailable")
    }
}

/// Display: the kit's Appearance group (theme, accent colour, CRT sweep)
/// plus the coloured menu-bar icon switch and the suite's shared
/// independent Show in Dock / Show in menu bar pair.
private struct DisplaySettingsPage: View {
    @EnvironmentObject var appState: ServicesAppState
    @AppStorage(VisualTheme.defaultsKey) private var theme: VisualTheme = .defaultTheme
    @AppStorage(MenuBarIconStyle.colouredDefaultsKey) private var colouredMenuBarIcon = true

    var body: some View {
        AppearanceSettingsSection {
            // Like the CRT sweep: shows what it does, so Off in Standard.
            ThemedSettingsSwitchRow(
                title: String(localized: "Colour menu-bar icon"),
                detail: theme.isRetro
                    ? String(localized: "On: the yellow pixel server stack. Off: one colour that matches the menu bar.")
                    : String(localized: "Retro CRT only. Standard always uses the one-colour menu-bar glyph."),
                isOn: Binding(get: { theme.isRetro && colouredMenuBarIcon }, set: { colouredMenuBarIcon = $0 }),
                enabled: theme.isRetro)
            Divider()
            ThemedSettingsSwitchRow(title: String(localized: "Show in Dock"), isOn: appState.showInDockBinding)
            Divider()
            ThemedSettingsSwitchRow(title: String(localized: "Show in menu bar"), isOn: appState.showInMenuBarBinding)
            Text("Both may be off. Open Services Hub from Finder or Spotlight, or run services-hub open to bring the window back.")
                .themedText(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 8)
        }
    }
}

private struct DiscoverySettingsPage: View {
    @EnvironmentObject var appState: ServicesAppState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // #28 phase 2: everything the scan finds, or only what you picked.
            ThemedSettingsGroup(title: String(localized: "View")) {
                ThemedSettingsControlRow(title: String(localized: "Show"),
                                         detail: String(localized: "Automatic: everything the scan finds, in sections. Manual: only what you picked, in your own folders.")) {
                    ThemedSegmentedPicker(String(localized: "Show"),
                                          selection: Binding(get: { appState.viewMode },
                                                             set: { appState.setViewModeShowingErrors($0) }),
                                          options: [(ViewMode.automatic, String(localized: "Automatic")),
                                                    (ViewMode.manual, String(localized: "Manual"))])
                }
                if appState.myListRefused {
                    Text("my-list.json in the services folder was not written by this version of Services Hub. It was left unchanged; move it away to start a new list.")
                        .themedText(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 8)
                }
            }
            ThemedSettingsGroup(title: String(localized: "Scan")) {
                ThemedSettingsSwitchRow(
                    title: String(localized: "Show system processes"),
                    detail: String(localized: "Apple and other system processes and launchd jobs. Off keeps Scan to your own servers, dashboards, bots and gateways."),
                    isOn: $appState.showSystemDiscovery)
                Divider()
                ThemedSettingsControlRow(title: String(localized: "Scan now"), detail: String(localized: "Lists listening ports and launchd jobs. Read-only: adding one only watches it.")) {
                    Button("Scan for Services…") { appState.presentingDiscovery = true }
                        .buttonStyle(.themed)
                        .opaqueCRTButton()
                }
                Divider()
                ThemedSettingsControlRow(title: String(localized: "Refresh automatically"),
                                         detail: String(localized: "Off: Services Hub scans only when you open it or click Refresh, and does nothing while closed. On: it also scans at this interval while closed.")) {
                    ThemedMenuPicker(String(localized: "Refresh automatically"), selection: $appState.autoRefresh,
                                     options: AutoRefresh.allCases.map { ($0, $0.label) })
                }
                .zIndex(1)
            }
            // The Retro picker's list opens over the Hidden group below.
            .zIndex(1)
            ThemedSettingsGroup(title: String(localized: "Hidden")) {
                ThemedSettingsControlRow(title: String(localized: "Hidden from the dashboard"),
                                         detail: String(localized: "Hidden items stay monitored. Use a row's … menu to hide or show it.")) {
                    Text("\(appState.automaticEntries.filter(\.hidden).count)").themedText(.label).foregroundStyle(.secondary)
                }
                Divider()
                ThemedSettingsSwitchRow(title: String(localized: "Show hidden items on the dashboard"),
                                        isOn: $appState.showHiddenServices)
            }
        }
    }
}

extension AutoRefresh {
    var label: String {
        switch self {
        case .off: return String(localized: "Off")
        case .every5m: return String(localized: "Every 5 minutes")
        case .every15m: return String(localized: "Every 15 minutes")
        case .every1h: return String(localized: "Every hour")
        case .every6h: return String(localized: "Every 6 hours")
        }
    }
}

/// Agents: where the bundled CLI lives and one line to hand an agent.
private struct AgentSettingsPage: View {
    @Environment(\.visualTheme) private var theme
    @State private var copied: String?

    /// The CLI inside this app bundle; the installed location when running
    /// outside a bundle (a development harness).
    static var cliPath: String {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else { return "/Applications/Services Hub.app/Contents/Helpers/services-hub" }
        return bundle.appendingPathComponent("Contents/Helpers/services-hub").path
    }

    static var agentInstruction: String { AgentInstruction.text(cliPath: cliPath) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            CLILinkGroup()
            ThemedSettingsGroup(title: String(localized: "Tell your agent")) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Paste this to your agent. It explains the command-line tool and how turning services on and off works.")
                        .themedText(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    copyRow(Self.agentInstruction, label: String(localized: "Agent instruction"))
                    Text("CLI: \(Self.cliPath)")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 7)
            }
        }
    }

    private func copyRow(_ text: String, label: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(theme.isRetro ? AnyShapeStyle(CRTPalette.muted) : AnyShapeStyle(.primary))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(copied == label ? String(localized: "Copied") : String(localized: "Copy")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                copied = label
            }
            .buttonStyle(.themed)
            .opaqueCRTButton()
            .controlSize(.small)
            .accessibilityLabel("Copy \(label)")
        }
    }
}

extension CLILink {
    /// This copy's link: `~/.local/bin/services-hub` (under the isolated home
    /// when `SERVICES_HUB_HOME_DIRECTORY` is set) → this bundle's helper. A
    /// copy that is not an app bundle (a development harness) has no helper.
    static func forThisApp(bundleURL: URL = Bundle.main.bundleURL) -> CLILink {
        CLILink(home: Paths.home, helperPath: bundleURL.pathExtension == "app" ? helperPath(bundleURL: bundleURL) : nil)
    }
}

/// Whether the user's terminal would find `~/.local/bin`: the app's own PATH
/// (from launchd) says nothing about that, so ask the user's login shell
/// once, interactively so it reads the same startup files a terminal does.
/// It prints a marker before PATH, so whatever those files print is ignored.
enum LoginShellPath {
    static func probe(timeout: TimeInterval = 3) async -> String? {
        await Task.detached(priority: .utility) { run(timeout: timeout) }.value
    }

    private static func run(timeout: TimeInterval) -> String? {
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/bin/zsh"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-l", "-i", "-c", "printf '\\n%s%s\\n' '\(CLILink.pathMarker)' \"$PATH\""]
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // Collect output as it comes: a background job the startup files
        // leave holding the pipe must not keep this waiting for EOF.
        let collected = ProbeOutput()
        output.fileHandleForReading.readabilityHandler = { collected.append($0.availableData) }
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch {
            output.fileHandleForReading.readabilityHandler = nil
            return nil
        }
        let finished = done.wait(timeout: .now() + timeout) == .success
        if finished {
            usleep(100_000) // let the handler drain what the shell wrote before exiting
        } else {
            process.terminate()
        }
        output.fileHandleForReading.readabilityHandler = nil
        return finished ? CLILink.parseProbe(collected.text) : nil
    }

    private final class ProbeOutput: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func append(_ more: Data) {
            lock.lock()
            data.append(more)
            lock.unlock()
        }
        var text: String {
            lock.lock()
            defer { lock.unlock() }
            return String(decoding: data, as: UTF8.self)
        }
    }
}

/// Settings › Agents › Command-line tool (#31): the `~/.local/bin` link the
/// app makes by itself, whether a terminal finds it, and Remove / Reinstall
/// (the same rules as `services-hub cli remove|install`).
private struct CLILinkGroup: View {
    private let link = CLILink.forThisApp()
    @State private var state: CLILink.State?
    @State private var removedByUser = false
    @State private var linkError: String?
    /// nil while checking; .some(nil) when the shell could not tell.
    @State private var onPath: Bool??

    var body: some View {
        ThemedSettingsGroup(title: String(localized: "Command-line tool")) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(shownPath)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            StatusIndicator(tone)
                            Text(stateText)
                                .themedText(.caption)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text(pathText)
                            .themedText(.caption)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    switch state {
                    case .installed?:
                        Button(String(localized: "Remove")) { change { try $0.remove() } }
                            .buttonStyle(.themed)
                            .opaqueCRTButton()
                            .controlSize(.small)
                    case .missing?, .otherCopy?:
                        Button(String(localized: "Reinstall")) { change { try $0.install() } }
                            .buttonStyle(.themed)
                            .opaqueCRTButton()
                            .controlSize(.small)
                            .disabled(!link.helperExists)
                    default:
                        EmptyView()
                    }
                }
                if let linkError {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        StatusIndicator(.problem)
                        Text(linkError).themedText(.caption).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.vertical, 7)
        }
        .task {
            refresh()
            let path = await LoginShellPath.probe()
            onPath = .some(path.map { CLILink.isOnPath(link.binDirectory, path: $0) })
        }
    }

    private var shownPath: String {
        let home = Paths.home
        return link.linkPath.hasPrefix(home + "/") ? "~" + link.linkPath.dropFirst(home.count) : link.linkPath
    }

    private var tone: StatusTone {
        switch state {
        case .installed?: return .good
        case .missing? where removedByUser: return .off
        default: return .warning
        }
    }

    private var stateText: String {
        switch state {
        case nil: return String(localized: "Checking…")
        case .installed?: return String(localized: "Linked to this copy of Services Hub.")
        case .missing? where removedByUser: return String(localized: "Removed. It stays removed until you reinstall it.")
        case .missing?: return String(localized: "Not linked yet: the path is free.")
        case let .otherCopy(target)?: return String(localized: "Linked to another copy of Services Hub: \(target)")
        case .foreignLink?, .foreignFile?:
            return String(localized: "This path is not Services Hub's, so it is left alone. Move it away to use this one.")
        }
    }

    private var pathText: String {
        switch onPath {
        case .none: return String(localized: "Checking your terminal's PATH…")
        case .some(.none): return String(localized: "Could not check your terminal's PATH. services-hub cli status tells from a terminal.")
        case .some(.some(true)): return String(localized: "~/.local/bin is on your terminal's PATH.")
        case .some(.some(false)):
            return String(localized: "~/.local/bin is not on your terminal's PATH. Add it with: \(Self.pathCommand)")
        }
    }

    static let pathCommand = #"echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zprofile"#

    private func refresh() {
        state = link.state()
        removedByUser = link.removedByUser
    }

    private func change(_ action: (CLILink) throws -> CLILink.State) {
        do {
            _ = try action(link)
            linkError = nil
        } catch let failure as CLILink.Failure {
            linkError = failure.message
        } catch {
            linkError = error.localizedDescription
        }
        refresh()
    }
}

private struct GeneralSettingsPage: View {
    @EnvironmentObject var appState: ServicesAppState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ThemedSettingsGroup(title: String(localized: "Startup")) {
                ThemedSettingsSwitchRow(title: String(localized: "Launch Services Hub at login"), isOn: appState.launchAtLoginBinding)
                if appState.loginItemNeedsApproval {
                    HStack(spacing: 8) {
                        StatusIndicator(.warning)
                        Text("Approve Services Hub in Login Items to finish enabling this.")
                            .themedText(.caption)
                        Spacer()
                        Button("Open Login Items…") { LoginItem.openSystemSettingsLoginItems() }
                            .buttonStyle(.themed)
                            .opaqueCRTButton()
                            .controlSize(.small)
                    }
                    .padding(.bottom, 7)
                }
            }
            ThemedSettingsGroup(title: String(localized: "Services")) {
                ThemedSettingsControlRow(title: String(localized: "Configured")) {
                    Text("\(appState.managed.count)").themedText(.label).foregroundStyle(.secondary)
                }
                Divider()
                ThemedSettingsControlRow(title: String(localized: "Services folder"), detail: String(localized: "Where your service files live.")) {
                    Button("Open Services Folder") {
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: Paths.pluginsAvailable)
                    }
                    .buttonStyle(.themed)
                    .opaqueCRTButton()
                }
            }
        }
    }
}

private struct AboutSettingsPage: View {
    var body: some View {
        ThemedSettingsGroup(title: "Services Hub") {
            HStack(alignment: .top, spacing: 12) {
                TicToolsIconView(brand: .servicesHub, size: 48)
                VStack(alignment: .leading, spacing: 6) {
                    Text("A control panel for your own servers, bots, and daemons.")
                        .themedText(.label)
                    Text("Services Hub shows what is running and listening on this Mac. Everything is read-only by default; turning an item on and off is an explicit opt-in per item.")
                        .themedText(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 7)
        }
    }
}

#!/usr/bin/env python3
from pathlib import Path
import sys

root = Path(__file__).resolve().parents[1]
app_state = (root / "Sources/ServicesHub/ServicesAppState.swift").read_text()
processes = (root / "Sources/ServicesHub/ServiceProcesses.swift").read_text()
form = (root / "Sources/ServicesHub/ServiceFormView.swift").read_text()
main_window = (root / "Sources/ServicesHub/MainWindow.swift").read_text()
delegate = (root / "Sources/ServicesHub/ServicesAppDelegate.swift").read_text()
section = (root / "Sources/ServicesHub/ServicesSection.swift").read_text()
scan_row = section.split("private func scanRow", 1)[1].split("private static func scanDetail", 1)[0]
popover = (root / "Sources/ServicesHub/ServicesPopover.swift").read_text()
paths = (root / "Sources/ServicesHub/Paths.swift").read_text()
widget_store = (root / "Sources/ServicesHub/WidgetSharedStore.swift").read_text()
manifest_store = (root / "Sources/ServicesHub/ServiceManifest.swift").read_text()
discovery_sheet = (root / "Sources/ServicesHub/ServiceDiscoverySheet.swift").read_text()
discovery = (root / "Sources/ServicesHub/ServiceDiscovery.swift").read_text()
curation = (root / "Sources/ServicesHub/ServiceCuration.swift").read_text()
open_url_body = curation.split("static func openURL(for manifest: ServiceManifest, scanPageURL: String?) -> URL? {", 1)[-1].split("\n    }", 1)[0]
snapshot_source = (root / "Sources/ServicesHub/ProcessSnapshot.swift").read_text()
automatic_list_menu = section.split("private func listMenuItems", 1)[1].split("let current = context.folder", 1)[0]
row_menu = (root / "Sources/ServicesHub/RowActionMenu.swift").read_text()
kit_dir = root / "Sources/TicToolsTheme"
kit_sources = "\n".join(p.read_text() for p in sorted(kit_dir.glob("*.swift")))
allowlist = (root / "scripts/release-allowlist.txt").read_text().splitlines()
themed_views = {"main window": main_window, "popover": popover, "services list": section,
                "form": form, "discovery sheet": discovery_sheet}

cooperative_toggle = app_state.split("private func toggleCooperative", 1)[-1].split("// MARK: - Launch at Login", 1)[0]
apply_statuses = app_state.split("private func applyManagedStatuses", 1)[-1].split("// MARK: - Widget snapshot", 1)[0]
switch_writer = processes.split("private static func writeSwitchState", 1)[-1].split("static func startManifest", 1)[0]

checks = {
    "browser action is conditional and uses NSWorkspace": 'if let url = DiscoveryCuration.openURL(for: service.manifest, scanPageURL: entry.pageURL)' in section
        and 'title: String(localized: "Open in Browser")' in section and 'NSWorkspace.shared.open(url)' in section,
    "browser action prefers the manifest address, then the scan page": "static func openURL(for manifest: ServiceManifest, scanPageURL: String?) -> URL?" in curation
        and "manifest.browserURL ?? scanPageURL.flatMap(URL.init(string:))" in open_url_body,
    "window and menu-bar share browser menu in both themes": 'ServicesSection()' in main_window
        and 'ServicesSection()' in popover and 'items: menuItems(service, entry: entry, context: context)' in section,
    "address override has a single field, automatic placeholder and inline error": form.count('fieldRow(String(localized: "Address to open"))') == 1
        and '$model.openURL' in form and 'model.build().defaultBrowserURL' in form
        and 'model.openURLValidationError' in form,
    "browser sources and tests are publicly exported": 'Sources/ServicesHub/ServiceBrowserAddress.swift' in allowlist
        and 'Tests/ServiceBrowserTests.swift' in allowlist,
    "launch-time autostart is supervised-only": "autoStartSupervisedServices" in app_state
        and ".supervised && state.wanted && state.canControl" in app_state,
    "respawn is supervised-only": "maybeRespawn" in app_state
        and "guard managed[idx].mode == .supervised, managed[idx].canControl else { continue }" in app_state,
    "cooperative toggle never persists intent": "private func toggleCooperative" in app_state
        and "UserDefaults" not in cooperative_toggle
        and "control.request(requestedAction)" in cooperative_toggle,
    "supervised intent is mode-scoped at load": "resolvedMode == .supervised" in app_state
        and "manifestWantedKey" in app_state,
    "trust launches only wanted supervised services": "func trustManaged" in app_state
        and ".supervised, managed[idx].wanted" in app_state,
    "edit never dispatches lifecycle actions": "enqueueSupervisedStart" not in app_state.split("func saveFromForm", 1)[1].split("func deleteService", 1)[0],
    "start does not stop first": "static func startManifest" in processes and "\n        stopManifest(m)" not in processes.split("static func startManifest", 1)[1].split("static func stopManifest", 1)[0],
    "later observed change clears stale notice": "if observedStateChanged { managed[idx].actionNotice = nil }" in app_state,
    "timeouts match an exact request identity": "timeOutPendingRequest(id: requestID)" in app_state,

    "lifecycle controls are mode-gated in form": "Start automatically when Services Hub launches" in form
        and "if model.mode == .supervised" in form
        and "ServiceMode.cooperative" in form,
    "app paths share isolated home resolver": "WidgetSharedStore.homeDirectoryURL.path" in paths,
    "isolated home override covers widget path": 'environment["SERVICES_HUB_HOME_DIRECTORY"]' in widget_store,
    "both service lists use the shared removal model": "ServicesSection()" in main_window
        and "ServicesSection()" in popover and "return appState.displayedGroups" in section,
    "only Manual exposes list membership actions": 'guard manual else { return [] }' in automatic_list_menu
        and '"Add to my list"' not in section
        and 'title: String(localized: "Remove from my list")' in section and 'appState.setPicked(target, false)' in section,
    "Manual's picker offers configured and discovered services": 'Button("Add to my list…") { appState.presentDiscovery() }' in section
        and '.sheet(isPresented: $appState.presentingDiscovery)' in main_window
        and 'appState.unpickedConfiguredServices' in discovery_sheet
        and 'Button("Pick") { appState.setPicked(.item(service.id), true) }' in discovery_sheet
        and 'Button("Pick") { appState.setPicked(.scan(item.id), true) }' in discovery_sheet,
    "configured Delete uses the mode and scan match policy": 'appState.viewMode.showsDelete(representedByScan: context.scanRepresented.contains(service.id))' in section,
    "unmanaged scan rows never offer Delete": '"Delete…"' not in scan_row and "confirmDelete" not in scan_row,
    "authorized services get explicit Start and Stop in both modes": '''        if service.canControl {
            let busy = service.mode == .cooperative && !service.control.canRequestAction
            items += [
                .divider(8),
                RowMenuItem(id: 9, title: String(localized: "Request Start"), enabled: !busy) { _ = appState.requestManaged(service.generation, start: true) },
                RowMenuItem(id: 10, title: String(localized: "Request Stop"), enabled: !busy) { _ = appState.requestManaged(service.generation, start: false) },
            ]
        }''' in section,
    "both themes render the same row actions": 'RetroRowMenuButton(accessibilityLabel: accessibilityLabel, items: items)' in row_menu
        and 'ForEach(items) { item in' in row_menu and 'action: item.action' in row_menu,
    "status polling is manifest-generation scoped": "let generation: ManifestGeneration" in app_state and "$0.generation == status.generation" in app_state,
    "pending action timeout is manifest-generation scoped": "$0.generation == generation" in app_state and "currentGeneration == generation" in app_state,
    "stop and remove hides the exact generation before stopping": "pendingRemovals.insert(generation)" in app_state
        and ("managed.remove(at: idx)" in app_state or "reconcileManaged(remaining)" in app_state),

    "managed state carries immutable generation identity": "var generation: ManifestGeneration" in app_state,
    "stop never adopts processes": "let candidates = ownedIdentity(m)" in processes and "processMatchesManifest($0" not in processes,
    "UI actions target exact manifest generations": "toggleManaged(service.generation)" in Path("Sources/ServicesHub/ServicesSection.swift").read_text() and "deleteService(service.generation" in Path("Sources/ServicesHub/ServicesSection.swift").read_text(),
    "stop path uses identity-bearing candidates": "ProcessIdentity" in processes and "isCurrentProcess" in processes,
    "stop helpers use bounded process-group output": "BoundedProcessRunner.output" in processes and all(token in discovery for token in (
        "enum BoundedProcessRunner",
        "posix_spawn(",
        "POSIX_SPAWN_SETPGROUP",
        "POSIX_SPAWN_CLOEXEC_DEFAULT",
        "kill(-group, SIGTERM)",
        "kill(-group, SIGKILL)",
    )) and "Pipe()" not in processes[processes.index("static func boundedHelperOutput("):],
    "supervised output is streamed through a bounded rotating writer": all(token in processes for token in (
        "m.resolvedMode == .supervised", "RotatingServiceLog(path: logPath)",
        "read(upToCount: 64 * 1_024)", "writer.append(data)",
    )),
    "conditional delete uses quarantine": "enabledEntryQuarantined" in manifest_store,

    "form sheet presents only on the main window": ".sheet(isPresented: $appState.presentingForm)" in main_window
        and ".sheet(" not in section,
    "authoring routes through the main window": "openMainWindow?()" in app_state
        and "private func presentForm" in app_state,
    "hiding the menu bar icon never strands the user": "applyPresence(appState.presence, atLaunch: true)" in delegate
        and "presence.showInDock ? .regular : .accessory" in delegate
        and "if !presence.showInMenuBar { openMainWindow() }" not in delegate
        and "if !loginLaunch { openMainWindow() }" in delegate
        and "openMainWindow()\n        return false" in delegate.split("applicationShouldHandleReopen", 1)[1],
    "Dock and menu-bar switches share the suite wording": 'ThemedSettingsSwitchRow(title: String(localized: "Show in Dock"), isOn: appState.showInDockBinding)' in main_window
        and 'ThemedSettingsSwitchRow(title: String(localized: "Show in menu bar"), isOn: appState.showInMenuBarBinding)' in main_window
        and "Both may be off." in main_window
        and main_window.index('"Show in Dock"') > main_window.index("AppearanceSettingsSection {")
        and "Show menu bar icon" not in main_window
        and "showMenuBarIcon" not in app_state + delegate + main_window,
    "popover gear opens the real Settings": 'TicToolsSettingsButton(help: String(localized: "Settings")) { appState.openSettings() }' in popover
        and "if popover.isShown { popover.performClose(nil) }\n        mainWindowController.show()" in delegate,
    "main menu routes clipboard shortcuts": "NSText.paste" in delegate
        and "NSText.selectAll" in delegate,
    "popover can open the main window": "appState.openMainWindow?()" in popover,
    "settings live inside the dashboard, not a window": "dashboardShowsSettings" in main_window
        and "DashboardSettingsView" in main_window
        and not (root / "Sources/ServicesHub/SettingsWindow.swift").exists(),

    "launchd services are controlled only through launchctl": "startLaunchdJob" in processes
        and "stopLaunchdJob" in processes
        and '"bootout"' in processes and '"kickstart"' in processes and '"bootstrap"' in processes,
    "launchd branch never signals the process directly": "kill(" not in processes.split("private static func startLaunchdJob", 1)[1].split("static func isManifestRunning", 1)[0],
    "system launchd labels are off-limits": 'hasPrefix("com.apple.")' in processes,
    "launchd manifests are always cooperative": "if launchd != nil || switchControl != nil || observe != nil { return .cooperative }" in manifest_store,
    "form save cannot strip a launchd binding": "launchdJob = m.launchd" in (root / "Sources/ServicesHub/ServiceFormModel.swift").read_text()
        and "launchd: launchdJob" in (root / "Sources/ServicesHub/ServiceFormModel.swift").read_text(),

    "switch manifests only write a state file, never touch a process": "writeSwitchState" in processes
        and processes.count("writeSwitchState(sw, manifest: m") == 2
        and "kill(" not in switch_writer
        and "Process(" not in switch_writer
        and "launchctl" not in switch_writer,
    "switch manifests are always cooperative": "if launchd != nil || switchControl != nil || observe != nil { return .cooperative }" in manifest_store,
    "switch and launchd bindings are mutually exclusive": "can be only one of launchd-backed, a switch or observe-only" in manifest_store,
    "form save cannot strip a switch binding": "switchControl = m.switchControl" in (root / "Sources/ServicesHub/ServiceFormModel.swift").read_text()
        and "switchControl: switchControl" in (root / "Sources/ServicesHub/ServiceFormModel.swift").read_text(),
    "no hardcoded first-party rows remain": "NetworkServerControl" not in app_state
        and "NetworkServer" not in section
        and "NetworkServer" not in main_window
        and "NetworkServer" not in paths,
    "stop and remove requires trust before dispatch": "guard !stopProcess || Self.authorized(s, defaults: defaults) else { return }" in app_state
        and app_state.index("guard !stopProcess || Self.authorized(s, defaults: defaults) else { return }") < app_state.index("pendingRemovals.insert(generation)"),
    "untrusted removal UI cannot request process control": 'alert.addButton(withTitle: String(localized: "Stop & Remove")).isEnabled = service.canControl' in section,
    "destructive callers keep captured generation authority": "deleteManifest(id:" not in manifest_store and "deleteManifest(id:" not in app_state and "replaceManifest(manifest, ifMatching: generation)" in app_state,
    "every surface installs the Services Hub theme root": ".themeRoot(brand: .servicesHub)" in main_window
        and ".themeRoot(brand: .servicesHub, allowsSweep: false)" in popover
        and ".themeRoot(brand: .servicesHub)" in form
        and ".themeRoot(brand: .servicesHub)" in discovery_sheet
        and "ServicesHubWindowChrome(theme: theme)" in main_window,
    "Settings carries the kit's Appearance section": "AppearanceSettingsSection {" in main_window
        and all(f"case .{page}: return String(localized: \"{title}\")" in (root / "Sources/ServicesHub/ServicesAppState.swift").read_text()
                for page, title in (("display", "Appearance"), ("discovery", "Discovery"), ("general", "General"),
                                    ("agents", "Agents"), ("about", "About"))),
    "menu-bar icon is static: no status, no animation":
        "allUp" not in (root / "Sources/ServicesHub/ServicesAppDelegate.swift").read_text()
        and "$managed" not in (root / "Sources/ServicesHub/ServicesAppDelegate.swift").read_text()
        and "Timer" not in (root / "Sources/ServicesHub/MenuBarIcon.swift").read_text()
        and "TicToolsLogo.serverStack" in (root / "Sources/ServicesHub/MenuBarIcon.swift").read_text(),
    "Retro row menus are themed, Standard keeps the native menu":
        "RowActionMenu(" in section and "Menu {" not in section
        and "if theme.isRetro {\n            RetroRowMenuButton" in (root / "Sources/ServicesHub/RowActionMenu.swift").read_text(),
    "window chrome changes only Retro; Standard keeps the system title bar":
        "window.titleVisibility = retro ? .hidden : .visible" in main_window
        and "window.styleMask.remove(.fullSizeContentView)" in main_window,
    "version appears only in the bottom-left Settings footer":
        '.safeAreaInset(edge: .bottom, alignment: .leading)' in main_window.split("struct DashboardSettingsView", 1)[-1]
        and 'Text("Version \\(appVersion)")' in main_window
        and '.frame(maxWidth: .infinity, alignment: .leading)' in main_window.split(".safeAreaInset", 1)[-1]
        and 'ThemedSettingsControlRow(title: "Version")' not in main_window
        and sum(view.count('Text("Version \\(appVersion)")') for view in themed_views.values()) == 1,
    "sheets read the stored theme, not the environment above their root": all(
        "@AppStorage(VisualTheme.defaultsKey) private var theme" in view for view in (form, discovery_sheet)),
    "no native-looking leftovers in themed views": not any(
        token in view for view in themed_views.values() for token in (
            ".toggleStyle(.switch)", ".borderedProminent", ".pickerStyle(.menu)", "Form {",
            "ContentUnavailableView", "DisclosureGroup", ".sectionCard()")),
    "status colours stay semantic, never the accent": "StatusTone" in section
        and "StatusIndicator(state.tone)" in section
        and not any(token in section for token in ("accentColor", "brand.accent", "Color.green", "Color.red", ".foregroundStyle(.red)", ".foregroundStyle(.orange)")),
    "vendored theme kit is presentation-only": kit_dir.joinpath("TicToolsTheme.swift").exists()
        and not any(token in kit_sources for token in (
            "Services.", "ManifestStore", "launchctl", "Process(", "kill(", "ServicesAppState")),
    "vendored kit and theme tests are publicly exported": all(
        f"Sources/TicToolsTheme/{p.relative_to(kit_dir).as_posix()}" in allowlist
        for p in kit_dir.rglob("*") if p.is_file() and p.name != ".DS_Store")
        and "Tests/ThemeSettingsTests.swift" in allowlist,
    "old theme helper removed": not (root / "Sources/ServicesHub/ViewHelpers.swift").exists(),
    "observe-only items can never start or stop anything":
        "// Observe-only items own no control channel; nothing can be started.\n        guard m.observe == nil else { return }" in processes
        and "    static func stopManifest(_ m: ServiceManifest) {\n        guard m.observe == nil else { return }" in processes
        and "guard managed[idx].manifest.hasControlChannel else { return false }" in (root / "Sources/ServicesHub/ServicesAppState.swift").read_text(),
    "menu-bar popover closes like a native menu extra":
        "popover.delegate = self" in (root / "Sources/ServicesHub/ServicesAppDelegate.swift").read_text()
        and "func popoverDidShow(_ notification: Notification) { panelCoordinator?.panelDidOpen() }" in (root / "Sources/ServicesHub/ServicesAppDelegate.swift").read_text()
        and "func popoverDidClose(_ notification: Notification) {\n        lastPopoverClose = Date()\n        appState.surfaceClosed(.popover)\n        RetroMenuPanelController.shared.close()\n        popover.behavior = .transient\n        panelCoordinator?.panelDidClose()\n    }" in (root / "Sources/ServicesHub/ServicesAppDelegate.swift").read_text()
        and "NSApplication.didResignActiveNotification" in (root / "Sources/ServicesHub/ServicesAppDelegate.swift").read_text()
        and "NSWorkspace.didWakeNotification" in (root / "Sources/ServicesHub/ServicesAppDelegate.swift").read_text()
        and "addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown])" in (root / "Sources/ServicesHub/MenuBarPanelCoordinator.swift").read_text()
        and 'Notification.Name("com.tictools.menubar.panelDidOpen")' in (root / "Sources/ServicesHub/MenuBarPanelCoordinator.swift").read_text(),
    # Issue #14: a busy, listening service is not shown Stopped by one slow probe.
    "tcp probe waits the manifest timeout, never a hard-coded 0.35 s":
        "timeout: TimeInterval = 0.35" not in processes
        and "let timeout = normalizedProbeTimeout(hc.timeoutSeconds) else { return .invalidCheck }\n            return tcpProbe(host: hc.host ?? \"127.0.0.1\", port: nwPort, timeout: timeout)" in processes
        and "case .waiting(let error), .failed(let error):" in processes,
    "one missed probe of a live listener is held, logged, then applied":
        "HealthProbeHold.decide(probeRunning: status.running, listener: status.listener," in app_state
        and "if decision.held { continue }" in app_state
        and "Services.logHealthProbe(line)" in app_state
        and apply_statuses.index("if decision.held { continue }") < apply_statuses.index("control.observe(running: status.running)")
        and apply_statuses.index("if decision.held { continue }") < apply_statuses.index("maybeRespawn("),
    "a failed listener lookup is unknown, not 'no listener'":
        "acceptedExitCodes: [0, 1]" in processes and "lookup == nil ? .lookupFailed" in processes,
    "probe diagnostics never carry the URL or error text":
        "static func httpProbeFailure" in processes
        and "localizedDescription" not in processes.split("static func httpProbeFailure", 1)[1].split("private static func httpProbe(", 1)[0]
        and "ControlSafety.safeLabel(managed[idx].id)" in app_state,
    "hold policy is shipped, tested and exported":
        "path = \"HealthProbeHold.swift\"" in (root / "Services Hub.xcodeproj/project.pbxproj").read_text()
        and "Tests/HealthProbeHoldTests.swift" in (root / "scripts/test-cooperative.sh").read_text()
        and "Sources/ServicesHub/HealthProbeHold.swift" in allowlist and "Tests/HealthProbeHoldTests.swift" in allowlist,
    # Issue #20: an unchanged state costs almost nothing at idle.
    "status rows publish only when they change":
        "@Published var managed" not in app_state
        and "willSet { if newValue != managed { objectWillChange.send() } }" in app_state
        and "struct ManagedServiceState: Identifiable, Equatable {" in app_state,
    "per-probe bookkeeping stays out of the published rows":
        "var lastObservedAt" not in app_state and "var probeMisses" not in app_state
        and "probeRecords[status.generation] = ProbeRecord(observedAt: status.observedAt, misses: decision.misses)" in app_state
        and "observedAt: lastObservedAt(state.generation)" in (root / "Sources/ServicesHub/ServicesHubCommandHandler.swift").read_text(),
    "a tick with nothing due does not hop threads":
        app_state.index("guard !due.isEmpty else {") < app_state.index("refreshInFlight = true\n        let probe = statusProbe"),
    "helper wait sleeps on events, never a fixed short period":
        "events.wait(until: deadline)" in discovery.split("    static func output(", 1)[1].split("private static func terminateHelperGroup", 1)[0]
        and "Thread.sleep" not in discovery.split("    static func output(", 1)[1].split("private static func terminateHelperGroup", 1)[0]
        and "EVFILT_PROC" in discovery and "NOTE_EXIT" in discovery and "events.stopWatchingPipe()" in discovery,
    "launchctl is asked only when a listener needs attributing":
        "let launchdListener = !listeners.isEmpty && !ownedListener" in processes,
    "pgrep stops at the first pattern that settles the answer":
        "patterns.allSatisfy(alive) : patterns.contains(where: alive)" in processes,
    # Issue #20 (2026-11-16 measurement): a status round answers pgrep checks
    # from one own-user snapshot and launches pgrep only where it can't.
    "status round: own-user snapshot first, pgrep fallback": (
        "if let processes { return processes.patternAlive(pattern) }\n"
        "                return !pidsMatchingCommand(pattern).isEmpty" in processes
        and "if let matches = snapshotMatches, matches.contains(where: isAlive) { return true }\n"
        "        return pgrep()" in snapshot_source
        and "pgrep: @escaping (String) -> [pid_t] = { Services.pidsMatchingCommand($0) }" in snapshot_source
        and "REG_EXTENDED | REG_NOSUB" in snapshot_source
        and "KERN_PROCARGS2" in snapshot_source
        and "KERN_PROC_UID, Int32(bitPattern: uid)" in snapshot_source
        and "proc_listallpids" not in snapshot_source and "PROC_PIDT_SHORTBSDINFO" not in snapshot_source
    ),
    "pgrep fallback is the pre-#20 call": (
        'arguments: ["-f", "--", pattern]' in processes
        and "return pids.filter { $0 != getpid() && isAlive($0) }" in processes
        and "executable: URL(fileURLWithPath: Paths.pgrep)," in processes
    ),
    "snapshot keeps only lines pgrep cannot read differently":
        "if byte < 0x20 || byte > 0x7E { printable = false }" in snapshot_source
        and "if empty { return .skipped(.emptyArgument, raw: line) }" in snapshot_source
        and "if found < argc { return .skipped(.missingArguments, raw: line) }" in snapshot_source
        and "== SZOMB" in snapshot_source,
    "pgrep snapshot excludes the app and its ancestors across users":
        "excluded: Set(ancestry(of: appPID, parent: kernelParentPID))" in snapshot_source
        and "[CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]" in snapshot_source
        and "return info.kp_eproc.e_ppid" in snapshot_source
        and "parent: Services.parentPID" not in snapshot_source
        and "!excluded.contains(entry.pid)" in snapshot_source
        and "guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }\n"
        "        return pid_t(info.pbi_ppid)" in processes,
    "a status round shares one snapshot and never reuses it":
        "let processes = ProcessSnapshotRound()\n            let managedStatuses" in app_state
        and "let observation = probe(manifest, processes)" in app_state
        and "Services.observation($0, processes: $1)" in app_state,
    "start/stop/ownership paths keep launching pgrep, no round":
        "static func isManifestRunning(_ m: ServiceManifest) -> Bool { observation(m).running }" in processes
        and "static func healthResponds(_ m: ServiceManifest) -> Bool { healthProbe(m) == nil }" in processes
        and "while isManifestRunning(m) && Date() < deadline" in processes
        and "processes: ProcessSnapshotRound? = nil" in processes
        and processes.count("ProcessSnapshotRound(") == 0
        and "otherwise a follow-up start would race with the dying process via pgrep." in processes,
    "process snapshot is shipped, tested and exported":
        "path = \"ProcessSnapshot.swift\"" in (root / "Services Hub.xcodeproj/project.pbxproj").read_text()
        and "Tests/ProcessSnapshotTests.swift" in (root / "scripts/test-cooperative.sh").read_text()
        and "Sources/ServicesHub/ProcessSnapshot.swift" in allowlist and "Tests/ProcessSnapshotTests.swift" in allowlist,
    "opening discovery sheet cannot scan": ".task" not in discovery_sheet
        and discovery_sheet.count("scanForServices()") == 1
        and 'Button("Scan") { appState.scanForServices() }' in discovery_sheet,
}

failed = [name for name, passed in checks.items() if not passed]
for name, passed in checks.items():
    print(f"{'PASS' if passed else 'FAIL'}: {name}")
if failed:
    sys.exit(1)
print(f"CooperativeWiringTests: PASS ({len(checks)} checks)")

import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The automatic view (#28): what the last scan found plus the owner's list
/// items, sorted into Favorites, Dashboards, Gateways & bots, Servers & APIs,
/// Background jobs and System (collapsed). Managed items keep their on/off
/// switch; scan rows are read-only. When there is nothing at all, an inviting
/// empty state explains how to add a service.
struct ServicesSection: View {
    @EnvironmentObject var appState: ServicesAppState
    @Environment(\.visualTheme) private var theme
    /// The row whose display name is being edited inline.
    @State private var renaming: ManifestGeneration?
    @State private var renamingScan: String?
    /// Manual mode (#28 phase 2): the folder being renamed or created inline.
    @State private var renamingFolder: String?
    @State private var creatingFolder = false

    var body: some View {
        let context = listContext
        VStack(spacing: 12) {
            if groups.isEmpty {
                if appState.discoveryInProgress { scanningCard } else if manual { manualEmptyCard } else { emptyCard }
            }
            ForEach(groups, id: \.key) { group in
                groupCard(group, context: context)
            }
            // Paired machines (#28 phase 3): one read-only card each.
            RemoteMachinesSection()
            if hiddenCount > 0 { hiddenBar }
            if manual { manualBar }
            addBar
        }
        // The Add/Edit form sheet is presented by MainWindowView (window-first);
        // presentNewService/editService bring the main window forward.
    }

    /// Automatic, or Manual: only the owner's picks in their folders.
    private var groups: [AutomaticGroup] {
        _ = appState.curationRevision
        return appState.displayedGroups
    }

    private var manual: Bool { appState.viewMode == .manual }

    private var hiddenCount: Int { appState.displayedHiddenCount }

    /// Folder placement in Manual, and which configured rows represent
    /// scan results in Automatic, computed once for the menu actions.
    private struct ListContext {
        var folder: [AutomaticEntry.Ref: String] = [:]
        var scanRepresented: Set<String> = []
    }

    private var listContext: ListContext {
        var context = ListContext()
        if manual {
            for entry in appState.manualEntries {
                if let folder = entry.folder { context.folder[entry.entry.ref] = folder }
            }
        } else {
            let matches = DiscoveryCuration.displayedItemIDs(discovery: appState.discoveryResults,
                                                             manifests: appState.managed.map(\.manifest))
            context.scanRepresented = Set(matches.values)
        }
        return context
    }

    // MARK: - Cards

    private var emptyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(String(localized: "Services"), systemImage: "square.stack.3d.up.fill")
            EmptyServicesState(
                addService: { appState.presentNewService() },
                addFromFile: addServiceFromFile,
                revealFolder: revealFolder
            )
        }
        .themedCard(padding: 14)
    }

    private var scanningCard: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Scanning ports and launchd jobs (read-only)…").themedText(.caption)
            Spacer()
        }
        .themedCard(padding: 14)
    }

    private func groupCard(_ group: AutomaticGroup, context: ListContext) -> some View {
        let collapsed = group.section == .system && !appState.showSystemSection
        let scans = Dictionary(appState.curatedDiscovery.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                if let folder = group.folder, renamingFolder == folder {
                    FolderNameField(current: folder, commit: { name in
                        if let name { appState.renameFolder(folder, to: name) }
                        renamingFolder = nil
                    }, cancel: { renamingFolder = nil })
                } else {
                    // A folder's name is the owner's text: never looked up as a translation.
                    sectionHeader(group.title, systemImage: Self.groupIcon(group), localize: group.folder == nil)
                }
                Text("\(group.entries.count)").themedText(.caption)
                Spacer()
                if group.section == .system {
                    // Apple/system entries: never removed, collapsed by default.
                    Button(collapsed ? String(localized: "Show") : String(localized: "Hide")) { appState.showSystemSection.toggle() }
                        .buttonStyle(.themed)
                        .opaqueCRTButton()
                        .controlSize(.small)
                }
                if let folder = group.folder { folderMenu(folder) }
            }
            if group.folder != nil && group.entries.isEmpty {
                Text("Empty. Move rows here with their … menu.").themedText(.caption)
            }
            if !collapsed {
                ForEach(Array(group.entries.enumerated()), id: \.element.ref) { index, entry in
                    if index > 0 { Divider() }
                    entryRow(entry, scans: scans, context: context)
                }
            }
        }
        .themedCard(padding: 14)
    }

    @ViewBuilder
    private func entryRow(_ entry: AutomaticEntry, scans: [String: CuratedDiscovery], context: ListContext) -> some View {
        if entry.missing {
            missingRow(entry, context: context)
        } else {
            switch entry.ref {
            case .item(let id):
                if let service = appState.managed.first(where: { $0.id == id }) { pluginRow(service, entry: entry, context: context) }
            case .scan(let key):
                if let row = scans[key] { scanRow(row, entry: entry, context: context) }
            }
        }
    }

    // MARK: - My list (#28 phase 2)

    private static func target(_ ref: AutomaticEntry.Ref) -> CurationTarget {
        switch ref {
        case .item(let id): return .item(id)
        case .scan(let key): return .scan(key)
        }
    }

    /// These commands edit the Manual list, not the scan-driven Automatic view.
    private func listMenuItems(_ entry: AutomaticEntry, context: ListContext) -> [RowMenuItem] {
        guard manual else { return [] }
        let target = Self.target(entry.ref)
        let current = context.folder[entry.ref]
        var items: [RowMenuItem] = [.divider(20)]
        for (index, folder) in appState.myList.folders.enumerated() where folder != current {
            items.append(RowMenuItem(id: 30 + index, title: String(localized: "Move to “\(folder)”")) {
                appState.moveShowingErrors(target, to: folder)
            })
        }
        if current != nil {
            let section = AutomaticGroup(section: entry.section, entries: []).title
            items.append(RowMenuItem(id: 22, title: String(localized: "Move to \(section)")) {
                appState.moveShowingErrors(target, to: nil)
            })
        }
        items.append(RowMenuItem(id: 23, title: String(localized: "Remove from my list")) {
            appState.setPicked(target, false)
        })
        return items
    }

    /// A pick that is neither in the services list nor in the last scan:
    /// kept with its name until the owner removes it.
    private func missingRow(_ entry: AutomaticEntry, context: ListContext) -> some View {
        let gone: String
        switch entry.ref {
        case .item: gone = String(localized: "No longer in your services")
        case .scan: gone = String(localized: "Not found in the last scan")
        }
        return HStack(alignment: .top, spacing: 8) {
            StatusIndicator(.off).padding(.top, 4)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(entry.name).font(.subheadline).lineLimit(1)
                    if entry.hidden { chip(String(localized: "hidden")) }
                }
                Text(gone).font(.caption2).foregroundStyle(detailStyle).lineLimit(1)
            }
            Spacer()
            starButton(Self.target(entry.ref), favorite: entry.favorite)
            RowActionMenu(accessibilityLabel: String(localized: "Actions for \(entry.name)"),
                          items: Array(listMenuItems(entry, context: context).dropFirst()))
        }
        .opacity(0.6)
    }

    /// The folder's … menu: rename, up/down, delete (only when empty).
    private func folderMenu(_ folder: String) -> some View {
        let folders = appState.myList.folders
        let index = folders.firstIndex(of: folder) ?? 0
        let empty = appState.myList.members(of: folder).isEmpty
        return RowActionMenu(accessibilityLabel: String(localized: "Actions for folder \(folder)"), items: [
            RowMenuItem(id: 1, title: String(localized: "Rename Folder…")) { renamingFolder = folder },
            RowMenuItem(id: 2, title: String(localized: "Move Up"), enabled: index > 0) {
                appState.moveFolder(folder, by: -1)
            },
            RowMenuItem(id: 3, title: String(localized: "Move Down"), enabled: index < folders.count - 1) {
                appState.moveFolder(folder, by: 1)
            },
            .divider(4),
            RowMenuItem(id: 5, title: String(localized: "Delete Folder"), destructive: true, enabled: empty) {
                appState.deleteFolder(folder)
            },
        ])
    }

    /// Manual only: a new folder, and picking configured or discovered services.
    private var manualBar: some View {
        HStack(spacing: 12) {
            if creatingFolder {
                FolderNameField(current: "", commit: { name in
                    if let name { appState.createFolder(name) }
                    creatingFolder = false
                }, cancel: { creatingFolder = false })
            } else {
                Button { creatingFolder = true } label: { Label("New Folder", systemImage: "folder.badge.plus") }
                    .buttonStyle(.themed)
                    .opaqueCRTButton()
                    .controlSize(.small)
                    .fixedSize()
            }
            Button("Add to my list…") { appState.presentDiscovery() }
                .buttonStyle(.themed)
                .opaqueCRTButton()
                .controlSize(.small)
                .fixedSize()
            Spacer()
        }
        .font(.caption)
    }

    private var manualEmptyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(String(localized: "My list"), systemImage: "checklist")
            ThemedEmptyState(String(localized: "Nothing picked yet"),
                             message: String(localized: "Manual shows only what you pick. Use Add to my list… to pick configured services or scan results."),
                             systemImage: "checklist")
                .frame(maxWidth: .infinity)
        }
        .themedCard(padding: 14)
    }

    private var addBar: some View {
        HStack(spacing: 12) {
            Button { appState.presentNewService() } label: { Label("Add Service", systemImage: "plus") }
                .buttonStyle(.themedProminent)
                .opaqueCRTButton()
                .controlSize(.small)
                .fixedSize()
            Button("Add from file…", action: addServiceFromFile)
                .buttonStyle(.themed)
                .opaqueCRTButton()
                .controlSize(.small)
                .fixedSize()
            Spacer()
            Button(action: revealFolder) { Image(systemName: "folder") }
                .buttonStyle(.themed)
                .opaqueCRTButton()
                .controlSize(.small)
                .help("Open the services folder")
                .accessibilityLabel("Open the services folder")
        }
        .font(.caption)
    }

    /// Hidden rows stay monitored; this line says how many and brings them back.
    private var hiddenBar: some View {
        HStack(spacing: 8) {
            Text(hiddenCount == 1 ? String(localized: "1 hidden item") : String(localized: "\(hiddenCount) hidden items"))
                .themedText(.caption)
            Button(appState.showHiddenServices ? String(localized: "Hide them") : String(localized: "Show")) { appState.showHiddenServices.toggle() }
                .buttonStyle(.themed)
                .opaqueCRTButton()
                .controlSize(.small)
            Spacer()
        }
    }

    private static func groupIcon(_ group: AutomaticGroup) -> String {
        if group.folder != nil { return "folder.fill" }
        switch group.section {
        case nil: return "star.fill"
        case .dashboards: return "macwindow"
        case .gateways: return "paperplane.fill"
        case .servers: return "server.rack"
        case .jobs: return "gearshape.2.fill"
        case .system: return "cpu"
        }
    }

    // MARK: - Rows

    /// A scan result: read-only, never controlled. Its ports and bind
    /// addresses, process, pid and launchd job; Open for a dashboard.
    private func scanRow(_ row: CuratedDiscovery, entry: AutomaticEntry, context: ListContext) -> some View {
        let item = row.item
        let live = item.pid != nil || !item.endpoints.isEmpty
        let menu: [RowMenuItem] = [
            RowMenuItem(id: 1, title: entry.favorite ? String(localized: "Remove from Favorites") : String(localized: "Add to Favorites")) {
                appState.setFavorite(.scan(item.id), !entry.favorite)
            },
            .divider(2),
            RowMenuItem(id: 3, title: String(localized: "Rename…")) { renamingScan = item.id },
            RowMenuItem(id: 4, title: String(localized: "Restore Original Name"), enabled: row.renamed) {
                appState.rename(.scan(item.id), to: nil)
            },
            RowMenuItem(id: 5, title: row.hidden ? String(localized: "Show") : String(localized: "Hide")) {
                appState.setHidden(.scan(item.id), !row.hidden)
            },
        ]
        return HStack(alignment: .top, spacing: 8) {
            StatusIndicator(live ? .good : .off).padding(.top, 4)
            VStack(alignment: .leading, spacing: 1) {
                if renamingScan == item.id {
                    InlineRenameField(current: row.displayName, commit: { name in
                        appState.rename(.scan(item.id), to: name)
                        renamingScan = nil
                    }, cancel: { renamingScan = nil })
                } else {
                    HStack(spacing: 6) {
                        Text(row.displayName).font(.subheadline).lineLimit(1)
                        if row.hidden { chip(String(localized: "hidden")) }
                    }
                }
                Text(Self.scanDetail(row)).font(.caption2).foregroundStyle(detailStyle).lineLimit(2)
            }
            Spacer()
            if let url = entry.pageURL.flatMap(URL.init(string:)) { openButton(url) }
            starButton(.scan(item.id), favorite: entry.favorite)
            RowActionMenu(accessibilityLabel: String(localized: "Actions for \(row.displayName)"),
                          items: menu + listMenuItems(entry, context: context))
        }
        .opacity(row.hidden ? 0.6 : 1)
    }

    /// `127.0.0.1:8080 · udp :5353 · node · pid 501 · launchd org.example.job`.
    private static func scanDetail(_ row: CuratedDiscovery) -> String {
        let item = row.item
        var parts = item.endpoints.map { $0.proto == "tcp" ? $0.displayLabel : "udp \($0.displayLabel)" }
        if let process = item.process, process != row.displayName { parts.append(process) }
        if let pid = item.pid { parts.append("pid \(pid)") }
        if let label = item.launchdLabel, label != row.displayName { parts.append("launchd \(label)") }
        if parts.isEmpty { parts.append(item.source) }
        return parts.joined(separator: " · ")
    }

    /// Opens a dashboard found by the scan (or the item's own address).
    private func openButton(_ url: URL) -> some View {
        Button(String(localized: "Open")) { NSWorkspace.shared.open(url) }
            .buttonStyle(.themed)
            .opaqueCRTButton()
            .controlSize(.small)
            .help(url.absoluteString)
    }

    /// Star: the row moves to Favorites on top (display only).
    private func starButton(_ target: CurationTarget, favorite: Bool) -> some View {
        let title = favorite ? String(localized: "Remove from Favorites") : String(localized: "Add to Favorites")
        return Button { appState.setFavorite(target, !favorite) } label: {
            Image(systemName: favorite ? "star.fill" : "star")
                .font(.caption)
                .foregroundStyle(favorite ? AnyShapeStyle(StatusTone.warning.color(in: theme)) : detailStyle)
        }
        .buttonStyle(.plain)
        .padding(.top, 2)
        .help(title)
        .accessibilityLabel(title)
    }

    /// Trusted services get a normal toggle row (+ a ⋯ menu); untrusted ones show
    /// what they would run + a Trust button, and cannot start until approved.
    /// Observe-only items have nothing to review: they get the normal row.
    @ViewBuilder
    private func pluginRow(_ service: ManagedServiceState, entry: AutomaticEntry, context: ListContext) -> some View {
        Group {
            if service.needsReview {
                untrustedRow(service, entry: entry, context: context)
            } else {
                trustedRow(service, entry: entry, context: context)
            }
        }
        .opacity(service.hidden ? 0.6 : 1)
    }

    /// The scan's Open address when the manifest has none of its own (the
    /// row menu's Open in Browser covers that one).
    private func pageURL(_ service: ManagedServiceState, _ entry: AutomaticEntry) -> URL? {
        guard service.manifest.browserURL == nil else { return nil }
        return entry.pageURL.flatMap(URL.init(string:))
    }

    @ViewBuilder
    private func nameLine(_ service: ManagedServiceState, badges: Bool) -> some View {
        if renaming == service.generation {
            InlineRenameField(current: service.name, commit: { name in
                appState.rename(.item(service.id), to: name)
                renaming = nil
            }, cancel: { renaming = nil })
        } else {
            HStack(spacing: 6) {
                Text(service.name).font(.subheadline)
                if badges {
                    kindBadge(service.kind)
                    if !service.manifest.hasControlChannel { chip(String(localized: "read-only")) }
                }
                if service.hidden { chip(String(localized: "hidden")) }
            }
        }
    }

    private func trustedRow(_ service: ManagedServiceState, entry: AutomaticEntry, context: ListContext) -> some View {
        let state = health(service)
        let showFault = state == .failed
        return HStack(alignment: .top, spacing: 8) {
            StatusIndicator(state.tone).padding(.top, 4)
            VStack(alignment: .leading, spacing: 1) {
                nameLine(service, badges: true)
                Text(managedSubtitle(service)).font(.caption2).foregroundStyle(detailStyle)
                if showFault, let fault = service.fault {
                    Label(String(localized: String.LocalizationValue(fault)), systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2).foregroundStyle(StatusTone.problem.color(in: theme))
                        .lineLimit(2).padding(.top, 1)
                }
                if let notice = service.actionNotice {
                    Label(String(localized: String.LocalizationValue(notice)), systemImage: "info.circle.fill")
                        .font(.caption2).foregroundStyle(StatusTone.warning.color(in: theme))
                        .lineLimit(3).padding(.top, 1)
                }
            }
            Spacer()
            if let url = pageURL(service, entry) { openButton(url) }
            starButton(.item(service.id), favorite: entry.favorite)
            rowMenu(service, entry: entry, context: context)
            // Supervised: the switch is persistent intent — it stays where you set it
            // and Services Hub enforces it. Cooperative: it mirrors observed reality
            // and each flip sends exactly one request.
            if service.canControl {
                Toggle(isOn: Binding(
                    get: { service.mode == .supervised ? service.wanted : service.running },
                    set: { _ in appState.toggleManaged(service.generation) }
                )) { EmptyView() }
                    .toggleStyle(.themedSwitch)
                    .labelsHidden()
                    .controlSize(.mini)
                    .accessibilityLabel(service.name)
                    .disabled(service.mode == .cooperative && !service.control.canRequestAction)
                    .help(toggleHelp(service))
            }
        }
        .help(showFault ? service.fault.map { String(localized: "\(service.name) failed to start:\n\($0)") } ?? "" : "")
    }

    private func toggleHelp(_ service: ManagedServiceState) -> String {
        switch service.mode {
        case .supervised:
            return service.wanted
                ? String(localized: "Stop and keep it stopped. Services Hub owns this service.")
                : String(localized: "Start and keep it running. Services Hub owns this service.")
        case .cooperative:
            return service.running
                ? String(localized: "Request Stop once. Another owner may restart this service later.")
                : String(localized: "Request Start once. Services Hub will not keep it running.")
        }
    }

    private func untrustedRow(_ service: ManagedServiceState, entry: AutomaticEntry, context: ListContext) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.shield.fill")
                .foregroundStyle(StatusTone.warning.color(in: theme)).font(.caption).padding(.top, 3)
            VStack(alignment: .leading, spacing: 1) {
                nameLine(service, badges: false)
                Text(managedSubtitle(service)).font(.caption2).foregroundStyle(detailStyle)
                Text("Can run: \(service.localizedCommandPreview)")
                    .font(.caption2).foregroundStyle(detailStyle).lineLimit(2)
            }
            Spacer()
            starButton(.item(service.id), favorite: entry.favorite)
            rowMenu(service, entry: entry, context: context)
            Button("Trust") { appState.trustManaged(service.generation) }
                .buttonStyle(.themed)
                .opaqueCRTButton()
                .controlSize(.small)
        }
        .help("Not trusted yet. Review the command above, then Trust. Control is a separate opt-in in Edit.")
    }

    /// Native pull-down in Standard; the themed Retro list in Retro.
    private func rowMenu(_ service: ManagedServiceState, entry: AutomaticEntry, context: ListContext) -> some View {
        RowActionMenu(accessibilityLabel: String(localized: "Actions for \(service.name)"),
                      items: menuItems(service, entry: entry, context: context))
    }

    private func menuItems(_ service: ManagedServiceState, entry: AutomaticEntry, context: ListContext) -> [RowMenuItem] {
        var items: [RowMenuItem] = [
            RowMenuItem(id: 1, title: String(localized: "Edit…")) { appState.editService(service.generation) },
            RowMenuItem(id: 2, title: String(localized: "Duplicate")) { appState.duplicateService(service.generation) },
            RowMenuItem(id: 3, title: String(localized: "Reveal Manifest")) { revealManifest(service) },
            RowMenuItem(id: 4, title: String(localized: "View Log")) { viewLog(service) },
            .divider(5),
            RowMenuItem(id: 6, title: String(localized: "Rename…")) { renaming = service.generation },
            RowMenuItem(id: 7, title: service.hidden ? String(localized: "Show") : String(localized: "Hide")) {
                appState.setHidden(.item(service.id), !service.hidden)
            },
            RowMenuItem(id: 14, title: entry.favorite ? String(localized: "Remove from Favorites") : String(localized: "Add to Favorites")) {
                appState.setFavorite(.item(service.id), !entry.favorite)
            },
        ] + listMenuItems(entry, context: context)
        if let url = DiscoveryCuration.openURL(for: service.manifest, scanPageURL: entry.pageURL) {
            items.insert(RowMenuItem(id: 13, title: String(localized: "Open in Browser")) {
                NSWorkspace.shared.open(url)
            }, at: 0)
        }
        if service.canControl {
            let busy = service.mode == .cooperative && !service.control.canRequestAction
            items += [
                .divider(8),
                RowMenuItem(id: 9, title: String(localized: "Request Start"), enabled: !busy) { _ = appState.requestManaged(service.generation, start: true) },
                RowMenuItem(id: 10, title: String(localized: "Request Stop"), enabled: !busy) { _ = appState.requestManaged(service.generation, start: false) },
            ]
        }
        if appState.viewMode.showsDelete(representedByScan: context.scanRepresented.contains(service.id)) {
            items += [.divider(11), RowMenuItem(id: 12, title: String(localized: "Delete…"), destructive: true) { confirmDelete(service) }]
        }
        return items
    }

    /// A small square/pill note beside the name (same look as the kind badge).
    private func chip(_ text: String) -> some View {
        let retro = theme.isRetro
        let shape = RoundedRectangle(cornerRadius: retro ? 0 : 20, style: .continuous)
        return Text(text)
            .font(.system(size: 9, weight: .medium, design: retro ? .monospaced : .default))
            .foregroundStyle(retro ? AnyShapeStyle(CRTPalette.dim) : AnyShapeStyle(.tertiary))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .overlay(shape.strokeBorder(retro ? CRTPalette.controlLine : Color.primary.opacity(0.15), lineWidth: 1))
    }

    /// Compact pill next to the service name: the listening port for servers
    /// (for example, ":8788", monospaced) or the word "daemon" for portless background processes.
    /// Retro: a square chip on the control hairline (kit tokens).
    private func kindBadge(_ kind: ServiceKind) -> some View {
        let retro = theme.isRetro
        let shape = RoundedRectangle(cornerRadius: retro ? 0 : 20, style: .continuous)
        return Text(String(localized: String.LocalizationValue(kind.badge)))
            .font(.system(size: 9, weight: .medium, design: kind.isServer || retro ? .monospaced : .default))
            .foregroundStyle(retro ? AnyShapeStyle(CRTPalette.muted) : AnyShapeStyle(.secondary))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(shape.fill(retro ? CRTPalette.panel : Color.primary.opacity(0.06)))
            .overlay(shape.strokeBorder(retro ? CRTPalette.controlLine : Color.clear, lineWidth: 1))
    }

    /// Secondary row text: Standard tertiary; Retro the kit's dim grey, which
    /// stays legible on the CRT floor (tertiary would sink into it).
    private var detailStyle: AnyShapeStyle {
        theme.isRetro ? AnyShapeStyle(CRTPalette.dim) : AnyShapeStyle(.tertiary)
    }

    // MARK: - Actions

    private func addServiceFromFile() {
        let panel = NSOpenPanel()
        // No extension filter: manifests arrive as .json, .service.json, or
        // agent-authored files with odd names — the JSON decode is the gate.
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = String(localized: "Add Service")
        panel.message = String(localized: "Choose a service manifest to enable (a JSON file describing the service)")
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try appState.enableFromFile(at: url.path)
        } catch {
            presentAlert(String(localized: "Couldn't add service"), String(localized: String.LocalizationValue(error.localizedDescription)))
        }
    }

    private func revealFolder() {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: Paths.pluginsAvailable)
    }

    private func revealManifest(_ service: ManagedServiceState) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: service.sourcePath)])
    }

    private func viewLog(_ service: ManagedServiceState) {
        let path = Services.logFilePath(for: service.manifest)
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        } else {
            presentAlert(String(localized: "No log yet"),
                         String(localized: "“\(service.name)” hasn't written any output since Services Hub last started it."))
        }
    }

    private func confirmDelete(_ service: ManagedServiceState) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Delete “\(service.name)”?")
        alert.informativeText = String(localized: "Removes the service from Services Hub. Files outside the hub are left untouched.")
        alert.addButton(withTitle: String(localized: "Stop & Remove")).isEnabled = service.canControl
        alert.addButton(withTitle: String(localized: "Remove Only"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn: appState.deleteService(service.generation, stopProcess: true)
        case .alertSecondButtonReturn: appState.deleteService(service.generation, stopProcess: false)
        default: break
        }
    }

    private func presentAlert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }

    // MARK: - Helpers

    /// Standard keeps the group's SF Symbol beside the title; Retro shows the
    /// kit's 8pt pixel heading alone, as on every tic-tools dashboard.
    private func sectionHeader(_ title: String, systemImage: String, localize: Bool = true) -> some View {
        HStack(spacing: 6) {
            if !theme.isRetro {
                Image(systemName: systemImage)
                    .font(.subheadline.weight(.semibold))
            }
            Text(localize ? String(localized: String.LocalizationValue(title)) : title)
                .themedText(.heading, standard: .subheadline.weight(.semibold))
                .foregroundStyle(.primary)
        }
        .padding(.vertical, theme.isRetro ? 3 : 0)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    /// Semantic status, never the accent (kit `StatusTone`).
    private enum Health {
        case running, failed, starting, stopping, off, unknown
        var tone: StatusTone {
            switch self {
            case .running: return .good
            case .failed: return .problem
            case .starting, .stopping, .unknown: return .warning
            case .off: return .off
            }
        }
    }

    private func health(running: Bool, wanted: Bool, fault: String?) -> Health {
        if running { return .running }
        if !wanted { return .off }
        return fault != nil ? .failed : .starting
    }

    private func health(_ service: ManagedServiceState) -> Health {
        if service.portInUseByOther { return .unknown }
        if !service.canControl { return service.running ? .running : .off }
        switch service.mode {
        case .supervised:
            // Intent vs. actual: red means wanted-but-failed, never just "off".
            return health(running: service.running, wanted: service.wanted, fault: service.fault)
        case .cooperative:
            if service.fault != nil, service.control.requestedAction != .stop { return .failed }
            switch service.control.displayState {
            case .running: return .running
            case .starting: return .starting
            case .stopping: return .stopping
            case .off: return .off
            }
        }
    }

    private func managedSubtitle(_ service: ManagedServiceState) -> String {
        switch health(service) {
        case .starting: return String(localized: "Starting… · \(service.subtitle)")
        case .stopping: return String(localized: "Stopping… · \(service.subtitle)")
        case .running: return String(localized: "Running · \(service.subtitle)")
        case .off: return String(localized: "Stopped · \(service.subtitle)")
        case .failed: return service.subtitle
        case .unknown: return String(localized: "Port in use by another process · unknown")
        }
    }
}

extension AutomaticGroup {
    var key: String { folder.map { "folder:" + $0 } ?? section?.rawValue ?? "favorites" }

    var title: String {
        if let folder { return folder }
        switch section {
        case nil: return String(localized: "Favorites")
        case .dashboards: return String(localized: "Dashboards")
        case .gateways: return String(localized: "Gateways & bots")
        case .servers: return String(localized: "Servers & APIs")
        case .jobs: return String(localized: "Background jobs")
        case .system: return String(localized: "System")
        }
    }
}

/// Translate the explanation, never the executable, argv, path or launchd label.
/// Keep ManagedServiceState.commandPreview English for the agent/CLI boundary.
private extension ManagedServiceState {
    var localizedCommandPreview: String {
        if manifest.observe != nil { return String(localized: "nothing — watched read-only") }
        if let sw = manifest.switchControl { return String(localized: "switch — writes \(sw.stateFile)") }
        if let job = manifest.launchd { return String(localized: "launchd job \(job.label)") }
        return commandPreview
    }
}

/// A folder's name, typed inline (new folder or rename). Return saves,
/// Escape cancels; an empty name changes nothing.
private struct FolderNameField: View {
    let commit: (String?) -> Void
    let cancel: () -> Void
    @State private var draft: String
    @FocusState private var focused: Bool

    init(current: String, commit: @escaping (String?) -> Void, cancel: @escaping () -> Void) {
        self.commit = commit
        self.cancel = cancel
        _draft = State(initialValue: current)
    }

    var body: some View {
        TextField("Folder name", text: $draft)
            .textFieldStyle(.themed)
            .font(.subheadline)
            .controlSize(.small)
            .frame(maxWidth: 200)
            .focused($focused)
            .onSubmit { commit(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : draft) }
            .onExitCommand(perform: cancel)
            .onAppear { focused = true }
            .help("Return saves · Escape cancels")
            .accessibilityLabel("Folder name")
    }
}

/// Shown in the services card when the user has no services yet.
private struct EmptyServicesState: View {
    let addService: () -> Void
    let addFromFile: () -> Void
    let revealFolder: () -> Void

    var body: some View {
        ThemedEmptyState(
            String(localized: "No services yet"),
            message: String(localized: "Add your own servers, bots, and daemons. Services Hub can keep them running for you, or just observe ones another tool owns."),
            systemImage: "square.stack.3d.up.slash"
        ) {
            VStack(spacing: 10) {
                Button(action: addService) { Label("Add Service", systemImage: "plus") }
                    .buttonStyle(.themedProminent)
                    .opaqueCRTButton()
                    .controlSize(.small)
                HStack(spacing: 12) {
                    Button("Add from file…", action: addFromFile)
                    Button("Open folder", action: revealFolder)
                }
                .buttonStyle(.plain)
                .opaqueCRTButton()
                .themedText(.caption)
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
    }
}

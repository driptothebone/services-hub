import AppKit
import SwiftUI

/// Explicitly user-triggered scan of what is listening on this Mac: ports
/// first, grouped into web dashboards & servers, bots & gateways and other,
/// each with its bind address, process, app and launchd job. Apple/system
/// entries, hidden ones and ones already in the list stay out of the way
/// unless asked for. Opening the sheet never scans; only the Scan button does.
/// "Add" watches an entry READ-ONLY — control is a separate, explicit opt-in.
/// In Manual, "Pick" adds a configured service or scan result to My List only.
struct ServiceDiscoverySheet: View {
    @EnvironmentObject var appState: ServicesAppState
    @State private var search = ""
    @State private var showHidden = false
    @State private var renaming: String?
    /// Read from storage, not `\.visualTheme`: this view installs the theme
    /// root itself, so the environment above it has no theme yet.
    @AppStorage(VisualTheme.defaultsKey) private var theme: VisualTheme = .defaultTheme

    private var rows: [CuratedDiscovery] {
        _ = appState.curationRevision
        return appState.curatedDiscovery
    }

    private var manual: Bool { appState.viewMode == .manual }

    private var visibleRows: [CuratedDiscovery] {
        DiscoveryCuration.visible(rows, showSystem: appState.showSystemDiscovery, showHidden: showHidden, search: search)
    }

    private var configuredChoices: [ManagedServiceState] {
        guard manual else { return [] }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return appState.unpickedConfiguredServices.filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        let configured = configuredChoices
        let scanned = visibleRows
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(manual ? String(localized: "Add to my list") : String(localized: "Scan for Services"))
                        .themedText(.heading, standard: .title3.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(manual
                         ? String(localized: "Pick a configured service or a scan result. Picking only changes My List.")
                         : String(localized: "Listening ports and launchd jobs on this Mac. Adding one only watches it; nothing is started, stopped or changed."))
                        .themedText(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Done") { appState.presentingDiscovery = false }
                    .buttonStyle(.themed)
                    .opaqueCRTButton()
            }
            filters
            if configured.isEmpty && appState.discoveryInProgress {
                scanningStatus.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if configured.isEmpty && appState.discoveryResults.isEmpty {
                ThemedEmptyState(String(localized: "Nothing scanned yet"),
                                 message: String(localized: "Scan lists what is listening on this Mac, plus your launchd jobs."),
                                 systemImage: "dot.radiowaves.left.and.right")
                    .frame(maxHeight: .infinity)
            } else if configured.isEmpty && scanned.isEmpty {
                ThemedEmptyState(String(localized: "Nothing to show"),
                                 message: emptyMessage,
                                 systemImage: "magnifyingglass")
                    .frame(maxHeight: .infinity)
            } else {
                let picked = manual ? appState.pickedScanKeys : nil
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if !configured.isEmpty { configuredCard(configured) }
                        if appState.discoveryInProgress {
                            scanningStatus
                        } else {
                            ForEach(DiscoveryGroup.allCases, id: \.self) { group in
                                let members = scanned.filter { $0.item.group == group }
                                if !members.isEmpty { groupCard(group, members, picked: picked) }
                            }
                        }
                    }
                }
            }
            HStack(alignment: .firstTextBaseline) {
                Text(footnote)
                    .themedText(.caption, standard: .caption2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Scan") { appState.scanForServices() }
                    .buttonStyle(.themedProminent)
                    .opaqueCRTButton()
                    .disabled(appState.discoveryInProgress)
            }
        }
        .padding(20)
        .frame(width: 680, height: 600)
        .themeRoot(brand: .servicesHub)
    }

    private var scanningStatus: some View {
        HStack {
            ProgressView().controlSize(.small)
            Text("Scanning ports and launchd jobs (read-only)…").themedText(.caption)
        }
    }

    private var filters: some View {
        HStack(spacing: 12) {
            TextField("Search", text: $search, prompt: Text(manual ? String(localized: "Search services")
                                                                 : String(localized: "Search name, port, app or job")))
                .textFieldStyle(.themed)
                .frame(maxWidth: 260)
                .accessibilityLabel(manual ? String(localized: "Search services") : String(localized: "Search scan results"))
            Spacer()
            Toggle(isOn: $appState.showSystemDiscovery) { Text("Show system").themedText(.label) }
                .toggleStyle(.themedSwitch)
                .controlSize(.mini)
                .help("Apple/system processes and jobs; hidden by default")
            Toggle(isOn: $showHidden) { Text("Show hidden").themedText(.label) }
                .toggleStyle(.themedSwitch)
                .controlSize(.mini)
        }
    }

    private var emptyMessage: String {
        let system = rows.filter { $0.item.system && !$0.inList }.count
        let hidden = rows.filter { $0.hidden && !$0.inList }.count
        var parts: [String] = []
        if !search.isEmpty { parts.append(String(localized: "No match for “\(search)”.")) }
        if !appState.showSystemDiscovery && system > 0 { parts.append(String(localized: "\(system) system entries are hidden by Show system.")) }
        if !showHidden && hidden > 0 { parts.append(String(localized: "\(hidden) entries you hid.")) }
        return parts.isEmpty ? String(localized: "Everything found is already in your list.") : parts.joined(separator: " ")
    }

    private var footnote: String {
        let added = rows.filter(\.inList).count
        let system = rows.filter { $0.item.system && !$0.inList }.count
        var text = added > 0 ? String(localized: "\(added) already in your list. ") : ""
        if !appState.showSystemDiscovery && system > 0 { text += String(localized: "\(system) system entries not shown. ") }
        return text + String(localized: "Names come from the process, app or launchd job; arguments and environment are never read.")
    }

    // MARK: - Groups and rows

    private func configuredCard(_ services: [ManagedServiceState]) -> some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            Text("Configured services")
                .themedText(.heading, standard: .subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            ForEach(services) { service in
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(service.name).font(.subheadline).lineLimit(1)
                            if service.hidden { chip(String(localized: "hidden")) }
                        }
                        Text(service.id).themedText(.caption, standard: .caption2).lineLimit(1)
                    }
                    .accessibilityElement(children: .combine)
                    Spacer(minLength: 8)
                    Button("Pick") { appState.setPicked(.item(service.id), true) }
                        .buttonStyle(.themed)
                        .opaqueCRTButton()
                        .controlSize(.small)
                        .help("Add it to my list (Manual). Display only: nothing is watched or changed.")
                        .accessibilityLabel("Pick \(service.name)")
                }
                .padding(.vertical, 2)
            }
        }
        .themedCard(padding: 12)
    }

    /// `picked`: Manual mode only, the scan keys already in my list.
    private func groupCard(_ group: DiscoveryGroup, _ members: [CuratedDiscovery], picked: Set<String>?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(String(localized: String.LocalizationValue(group.displayName)))
                    .themedText(.heading, standard: .subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text("\(members.count)").themedText(.caption)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            ForEach(Array(members.enumerated()), id: \.element.id) { index, row in
                if index > 0 { Divider() }
                resultRow(row, picked: picked.map { $0.contains(row.id) })
            }
        }
        .themedCard(padding: 12)
    }

    /// `picked`: nil in Automatic; in Manual whether the row is in my list
    /// (then a Pick button adds it there, display only, nothing is watched).
    private func resultRow(_ row: CuratedDiscovery, picked: Bool?) -> some View {
        let item = row.item
        return HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                if renaming == item.id {
                    InlineRenameField(current: row.displayName, commit: { name in
                        appState.rename(.scan(item.id), to: name)
                        renaming = nil
                    }, cancel: { renaming = nil })
                } else {
                    HStack(spacing: 6) {
                        Text(row.displayName).font(.subheadline).lineLimit(1)
                        if item.system { chip(String(localized: "system")) }
                        if row.hidden { chip(String(localized: "hidden")) }
                        if row.inList { chip(String(localized: "in list")) }
                        if picked == true { chip(String(localized: "in my list")) }
                    }
                }
                if !item.endpoints.isEmpty {
                    Text(endpointText(item))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(theme.isRetro ? AnyShapeStyle(CRTPalette.muted) : AnyShapeStyle(.secondary))
                        .lineLimit(2)
                }
                Text(detailText(row))
                    .font(.caption2)
                    .foregroundStyle(theme.isRetro ? AnyShapeStyle(CRTPalette.dim) : AnyShapeStyle(.tertiary))
                    .lineLimit(2)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            if let picked {
                Button("Pick") { appState.setPicked(.scan(item.id), true) }
                    .buttonStyle(.themed)
                    .opaqueCRTButton()
                    .controlSize(.small)
                    .disabled(picked)
                    .help("Add it to my list (Manual). Display only: nothing is watched or changed.")
                    .accessibilityLabel("Pick \(row.displayName)")
            }
            Button("Add") { add(row) }
                .buttonStyle(.themed)
                .opaqueCRTButton()
                .controlSize(.small)
                .disabled(row.inList || DiscoveryCuration.manifest(for: item, name: row.displayName) == nil)
                .help("Watch it read-only in Services Hub. Control is a separate opt-in in Edit.")
                .accessibilityLabel("Add \(row.displayName)")
            RowActionMenu(accessibilityLabel: String(localized: "Actions for \(row.displayName)"), items: [
                RowMenuItem(id: 1, title: String(localized: "Rename…")) { renaming = item.id },
                RowMenuItem(id: 2, title: String(localized: "Restore Original Name"), enabled: row.renamed) {
                    appState.rename(.scan(item.id), to: nil)
                },
                RowMenuItem(id: 3, title: row.hidden ? String(localized: "Show") : String(localized: "Hide")) { appState.setHidden(.scan(item.id), !row.hidden) },
            ])
        }
        .padding(.vertical, 2)
        .opacity(row.hidden ? 0.6 : 1)
    }

    /// `127.0.0.1:8080 · :8443 · udp :5353`, TCP first; a wildcard bind
    /// (all addresses) shows the port alone (#32).
    private func endpointText(_ item: DiscoveredService) -> String {
        item.endpoints.map { $0.proto == "tcp" ? $0.displayLabel : "udp \($0.displayLabel)" }.joined(separator: " · ")
    }

    private func detailText(_ row: CuratedDiscovery) -> String {
        let item = row.item
        var parts: [String] = []
        if let process = item.process { parts.append(process) }
        if let pid = item.pid { parts.append("pid \(pid)") }
        if let app = item.app, app != row.displayName { parts.append("app \(app)") }
        if let label = item.launchdLabel, label != row.displayName { parts.append("launchd \(label)") }
        if row.renamed, item.name != row.displayName { parts.append(String(localized: "was \(item.name)")) }
        if parts.isEmpty { parts.append(item.source) }
        return parts.joined(separator: " · ")
    }

    private func chip(_ text: String) -> some View {
        let retro = theme.isRetro
        let shape = RoundedRectangle(cornerRadius: retro ? 0 : 20, style: .continuous)
        return Text(text)
            .font(.system(size: 9, weight: .medium, design: retro ? .monospaced : .default))
            .foregroundStyle(retro ? AnyShapeStyle(CRTPalette.dim) : AnyShapeStyle(.tertiary))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .overlay(shape.strokeBorder(retro ? CRTPalette.controlLine : Color.primary.opacity(0.15), lineWidth: 1))
    }

    private func add(_ row: CuratedDiscovery) {
        do {
            // The in-app click is the review: the row showed exactly what is
            // watched. Trust grants nothing by itself; control stays off.
            try appState.addFromScan(row.item.id, trust: true)
        } catch {
            let alert = NSAlert()
            alert.messageText = String(localized: "Couldn't add “\(row.displayName)”")
            alert.informativeText = String(localized: String.LocalizationValue(error.localizedDescription))
            alert.alertStyle = .warning
            alert.runModal()
        }
    }
}

import AppKit
import SwiftUI

/// Paired machines in the popover and the window (#28 phase 3): one card per
/// machine with the same sections as this Mac. Rows are read-only (no on/off
/// over the network). A machine that does not answer shows one line, with
/// when it last answered, never an empty or stale list.
struct RemoteMachinesSection: View {
    @EnvironmentObject var appState: ServicesAppState
    @Environment(\.visualTheme) private var theme

    var body: some View {
        ForEach(appState.remoteMachines) { state in
            machineCard(state)
        }
    }

    private func machineCard(_ state: RemoteMachineState) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                if !theme.isRetro {
                    Image(systemName: "desktopcomputer").font(.subheadline.weight(.semibold))
                }
                Text(state.machine.name)
                    .themedText(.heading, standard: .subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                StatusIndicator(Self.tone(state.status))
                Spacer()
                Text(state.machine.address).themedText(.caption).lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            if state.status == .reachable {
                let groups = state.groups
                if groups.isEmpty {
                    Text("Nothing listening and no running user services.").themedText(.caption)
                }
                ForEach(groups, id: \.key) { group in
                    groupBlock(group, state: state)
                }
            } else {
                Text(Self.statusLine(state)).themedText(.caption).fixedSize(horizontal: false, vertical: true)
            }
        }
        .themedCard(padding: 14)
    }

    private func groupBlock(_ group: AutomaticGroup, state: RemoteMachineState) -> some View {
        let rows = Dictionary(state.results.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(group.title).themedText(.label).foregroundStyle(.secondary)
                Text("\(group.entries.count)").themedText(.caption)
                Spacer()
            }
            // System stays collapsed here too: its count only.
            if group.section != .system {
                ForEach(Array(group.entries.enumerated()), id: \.element.ref) { index, entry in
                    if index > 0 { Divider() }
                    entryRow(entry, rows: rows)
                }
            }
        }
    }

    /// Remote groups hold scan rows only (nothing there is a list item).
    @ViewBuilder
    private func entryRow(_ entry: AutomaticEntry, rows: [String: DiscoveredService]) -> some View {
        switch entry.ref {
        case .scan(let key):
            if let row = rows[key] { remoteRow(row, entry: entry) }
        case .item:
            EmptyView()
        }
    }

    /// Name, ports and process; Open when the page is reachable from this Mac.
    private func remoteRow(_ row: DiscoveredService, entry: AutomaticEntry) -> some View {
        HStack(alignment: .top, spacing: 8) {
            StatusIndicator(.good).padding(.top, 4)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.name).font(.subheadline).lineLimit(1)
                Text(Self.detail(row)).font(.caption2).foregroundStyle(detailStyle).lineLimit(2)
            }
            Spacer()
            if let url = entry.pageURL.flatMap(URL.init(string:)) {
                Button(String(localized: "Open")) { NSWorkspace.shared.open(url) }
                    .buttonStyle(.themed)
                    .opaqueCRTButton()
                    .controlSize(.small)
                    .help(url.absoluteString)
            }
        }
    }

    /// `*:8080 · python3 · systemd example-gateway.service`.
    static func detail(_ row: DiscoveredService) -> String {
        // An IPv4 and an IPv6 wildcard on one port are two endpoints (their
        // family decides which one answers) but read the same here: show one.
        var parts: [String] = []
        for text in row.endpoints.map({ $0.proto == "tcp" ? $0.displayLabel : "udp \($0.displayLabel)" }) where !parts.contains(text) {
            parts.append(text)
        }
        if let process = row.process, process != row.name { parts.append(process) }
        if let unit = row.launchdLabel, unit != row.name { parts.append(unit.hasSuffix(".service") ? "systemd \(unit)" : "launchd \(unit)") }
        if parts.isEmpty { parts.append(row.source) }
        return parts.joined(separator: " · ")
    }

    static func tone(_ status: RemoteMachineState.Status) -> StatusTone {
        switch status {
        case .reachable: return .good
        case .notYetReached: return .off
        case .unreachable, .invalidReply: return .warning
        case .unauthorized: return .problem
        }
    }

    /// Settings › Machines: the status in a few words.
    static func statusLabel(_ state: RemoteMachineState) -> String {
        let seen = state.lastSeen.map { $0.formatted(date: .omitted, time: .shortened) }
        switch state.status {
        case .reachable: return seen.map { String(localized: "Answered at \($0)") } ?? String(localized: "Answered")
        case .notYetReached: return String(localized: "Not asked yet")
        case .unreachable: return seen.map { String(localized: "Unreachable, last seen at \($0)") } ?? String(localized: "Unreachable")
        case .unauthorized: return String(localized: "Token refused")
        case .invalidReply: return String(localized: "Unexpected answer")
        }
    }

    static func statusLine(_ state: RemoteMachineState) -> String {
        let seen = state.lastSeen.map { $0.formatted(date: .omitted, time: .shortened) }
        switch state.status {
        case .reachable, .notYetReached:
            return String(localized: "Not asked yet. It is asked when you open Services Hub or click Refresh.")
        case .unreachable:
            return seen.map { String(localized: "Unreachable. Last seen at \($0).") }
                ?? String(localized: "Unreachable. Not seen since Services Hub started.")
        case .unauthorized:
            return String(localized: "Refused: the token was revoked or is wrong. Pair again in Settings › Machines.")
        case .invalidReply:
            return String(localized: "It answered, but not with a scan this version understands.")
        }
    }

    private var detailStyle: AnyShapeStyle {
        theme.isRetro ? AnyShapeStyle(CRTPalette.dim) : AnyShapeStyle(.tertiary)
    }
}

import SwiftUI
import WidgetKit

// Services Hub status widget. Reads the snapshot the menu-bar app writes to
// ~/.config/services-hub/status.json (WidgetSharedStore — shared with the app
// target). No App Group: this extension ships non-sandboxed so it can read the
// plain file directly, which is the only path that works under the project's
// self-signed / no-team signing.

@main
struct ServicesHubWidgetBundle: WidgetBundle {
    var body: some Widget {
        ServicesHubWidget()
    }
}

struct ServicesHubWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "com.local.servicesapp.status", provider: StatusProvider()) { entry in
            StatusView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Services")
        .description("Live status of your Services Hub services.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct StatusEntry: TimelineEntry {
    let date: Date
    let snapshot: ServiceStatusSnapshot?
}

struct StatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> StatusEntry {
        StatusEntry(date: Date(), snapshot: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping (StatusEntry) -> Void) {
        completion(StatusEntry(date: Date(), snapshot: WidgetSharedStore.read()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<StatusEntry>) -> Void) {
        let entry = StatusEntry(date: Date(), snapshot: WidgetSharedStore.read())
        // The app pushes reloads on change; this 5-min cadence is a self-heal net
        // against WidgetKit reload throttling.
        let next = Calendar.current.date(byAdding: .minute, value: 5, to: Date())
            ?? Date().addingTimeInterval(300)
        var entries = [entry]
        if let snapshot = entry.snapshot, !snapshot.isStale(at: entry.date) {
            // Schedule the stale visual in advance: app termination cannot push
            // a reload, and WidgetKit may delay the next provider invocation.
            entries.append(StatusEntry(date: snapshot.expiresAt, snapshot: snapshot))
        }
        completion(Timeline(entries: entries, policy: .after(next)))
    }
}

struct StatusView: View {
    let entry: StatusEntry
    @Environment(\.widgetFamily) private var family

    private var rows: [ServiceStatusSnapshot.Row] { entry.snapshot?.rows ?? [] }
    private var stale: Bool { entry.snapshot?.isStale(at: entry.date) ?? true }
    private var maxRows: Int { family == .systemSmall ? 4 : 6 }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            header
            if rows.isEmpty {
                Spacer(minLength: 0)
                Text("No services").font(.caption2).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                ForEach(Array(rows.prefix(maxRows))) { row in
                    HStack(spacing: 6) {
                        Circle().fill(stale ? Color.secondary : color(row.state)).frame(width: 7, height: 7)
                        Text(row.name).font(.caption2).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                }
                if rows.count > maxRows {
                    Text("+\(rows.count - maxRows) more")
                        .font(.system(size: 9)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 5) {
            Image(systemName: "square.stack.3d.up.fill").font(.caption2)
            Text("Services").font(.caption.weight(.semibold))
            Spacer(minLength: 0)
            if stale {
                Text("Stale").font(.caption2).foregroundStyle(.secondary)
            } else if !rows.isEmpty {
                Text("\(rows.filter { $0.state == .running }.count)/\(rows.count)")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func color(_ s: ServiceStatusSnapshot.State) -> Color {
        switch s {
        case .running: return .green
        case .failed: return .red
        case .starting, .stopping: return .orange
        case .off: return .secondary
        }
    }
}

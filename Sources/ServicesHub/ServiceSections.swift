import Foundation

/// The automatic view's sections (#28). Pure and deterministic: the same
/// inputs always land in the same section. Order of the rules:
///
/// 1. **System**: Apple/system entries (the scanner's existing `system` flag).
/// 2. **Dashboards**: a listening TCP port answered `GET /` with a web page
///    (`WebPageProbe`).
/// 3. **Gateways & bots**: the name, process, app or launchd label contains
///    `gateway`, `bot`, `telegram` or `relay` (case-insensitive).
/// 4. **Servers & APIs**: any other listening port (TCP or UDP).
/// 5. **Background jobs**: everything else (launchd jobs without a port).
///
/// Favorites are not a section of their own: a starred row is shown in the
/// Favorites group on top instead of its section.
enum ServiceSection: String, Codable, CaseIterable {
    case dashboards
    case gateways
    case servers
    case jobs
    case system

    /// English title; the views localize it.
    var title: String {
        switch self {
        case .dashboards: return "Dashboards"
        case .gateways: return "Gateways & bots"
        case .servers: return "Servers & APIs"
        case .jobs: return "Background jobs"
        case .system: return "System"
        }
    }
}

enum SectionRules {
    /// Substrings that put a row in Gateways & bots (rule 3).
    static let gatewayWords = ["gateway", "bot", "telegram", "relay"]

    static func isGateway(_ names: [String?]) -> Bool {
        let text = names.compactMap { $0?.lowercased() }.joined(separator: " ")
        return gatewayWords.contains(where: text.contains)
    }

    static func section(system: Bool, servesPage: Bool, names: [String?], hasPorts: Bool) -> ServiceSection {
        if system { return .system }
        if servesPage { return .dashboards }
        if isGateway(names) { return .gateways }
        return hasPorts ? .servers : .jobs
    }
}

/// "Refresh automatically" (Settings › Discovery, `services-hub settings
/// auto-refresh`). Off by default: the app only scans when a window or the
/// popover opens, or on Refresh.
enum AutoRefresh: String, CaseIterable, Codable {
    case off
    case every5m = "5m"
    case every15m = "15m"
    case every1h = "1h"
    case every6h = "6h"

    static let defaultsKey = "discovery.autoRefresh"

    var interval: TimeInterval? {
        switch self {
        case .off: return nil
        case .every5m: return 5 * 60
        case .every15m: return 15 * 60
        case .every1h: return 60 * 60
        case .every6h: return 6 * 60 * 60
        }
    }

    /// Unknown or missing stored values read as off.
    static func load(from defaults: UserDefaults) -> AutoRefresh {
        defaults.string(forKey: defaultsKey).flatMap(AutoRefresh.init(rawValue:)) ?? .off
    }
}

/// One row of the automatic view: a list item (manifest id) or a scan result
/// (stable scan key). Sorting and grouping only; the views look the row up.
struct AutomaticEntry: Equatable {
    enum Ref: Hashable {
        case item(String)
        case scan(String)
    }
    let ref: Ref
    let name: String
    let section: ServiceSection
    var firstPort: Int? = nil
    var favorite = false
    var hidden = false
    /// The dashboard's address for the Open link.
    var pageURL: String? = nil
    /// Manual view only: a pick that is neither a list item nor in the last
    /// scan (`ManualLayout`).
    var missing = false
}

struct AutomaticGroup: Equatable {
    /// nil: the Favorites group, or the owner's folder when `folder` is set.
    let section: ServiceSection?
    let entries: [AutomaticEntry]
    /// Manual view only: a user-named folder (#28 phase 2).
    var folder: String? = nil
}

/// A list item (manifest) as the automatic view needs it. `match` is the
/// last scan's row for the same job, port or scan key, when there is one:
/// the item then takes that row's section and Open address.
struct AutomaticItemInput {
    let id: String
    let name: String
    var hidden = false
    /// Display name, manifest name, id, launchd label: for the gateway rule.
    var names: [String?] = []
    /// The port its health check uses, if any.
    var port: Int? = nil
    var match: (section: ServiceSection, pageURL: String?)? = nil
}

/// A scan result as the automatic view needs it.
struct AutomaticScanInput {
    let key: String
    let name: String
    let section: ServiceSection
    var hidden = false
    var firstPort: Int? = nil
    var pageURL: String? = nil
    /// Already watched by a list item: that item's row stands for it.
    var inList = false
}

enum AutomaticLayout {
    /// Every list item and every scan result not already in the list, with
    /// its section and favorite flag. `favorites` holds curation storage keys
    /// (`item:<id>`, `scan:<key>`).
    static func entries(items: [AutomaticItemInput], scans: [AutomaticScanInput], favorites: Set<String>) -> [AutomaticEntry] {
        let listed = items.map { item -> AutomaticEntry in
            let section = item.match?.section
                ?? SectionRules.section(system: false, servesPage: false, names: item.names, hasPorts: item.port != nil)
            let ref = AutomaticEntry.Ref.item(item.id)
            return AutomaticEntry(ref: ref, name: item.name, section: section, firstPort: item.port,
                                  favorite: favorites.contains(storageKey(ref)), hidden: item.hidden,
                                  pageURL: item.match?.pageURL)
        }
        let scanned = scans.filter { !$0.inList }.map { scan -> AutomaticEntry in
            let ref = AutomaticEntry.Ref.scan(scan.key)
            return AutomaticEntry(ref: ref, name: scan.name, section: scan.section, firstPort: scan.firstPort,
                                  favorite: favorites.contains(storageKey(ref)), hidden: scan.hidden,
                                  pageURL: scan.pageURL)
        }
        return listed + scanned
    }

    /// Favorites first, then the sections in `ServiceSection` order; empty
    /// groups are left out. Hidden rows only with `showHidden`. Inside a group
    /// rows sort by name, then port, then identity, so a rescan never
    /// reshuffles equal names.
    static func groups(_ entries: [AutomaticEntry], showHidden: Bool) -> [AutomaticGroup] {
        let shown = entries.filter { showHidden || !$0.hidden }
        var result: [AutomaticGroup] = []
        let favorites = sorted(shown.filter(\.favorite))
        if !favorites.isEmpty { result.append(AutomaticGroup(section: nil, entries: favorites)) }
        for section in ServiceSection.allCases {
            let members = sorted(shown.filter { !$0.favorite && $0.section == section })
            if !members.isEmpty { result.append(AutomaticGroup(section: section, entries: members)) }
        }
        return result
    }

    static func sorted(_ entries: [AutomaticEntry]) -> [AutomaticEntry] {
        entries.sorted { a, b in
            let order = a.name.localizedCaseInsensitiveCompare(b.name)
            if order != .orderedSame { return order == .orderedAscending }
            let ap = a.firstPort ?? Int.max, bp = b.firstPort ?? Int.max
            if ap != bp { return ap < bp }
            return storageKey(a.ref) < storageKey(b.ref)
        }
    }

    /// The same key `CurationTarget.storageKey` uses for names, hidden rows
    /// and favorites.
    static func storageKey(_ ref: AutomaticEntry.Ref) -> String {
        switch ref {
        case .item(let id): return "item:" + id
        case .scan(let key): return "scan:" + key
        }
    }
}

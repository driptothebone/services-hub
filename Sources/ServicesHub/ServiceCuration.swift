import Foundation

/// The owner's curation of what Services Hub shows: display-name overrides,
/// hidden entries and favorites (#28), for both the user's list (keyed by manifest id) and scan
/// results (keyed by the scan's stable key). Display only: renaming never
/// rewrites a manifest (that would drop its trust and control permission), and
/// hiding never stops, removes or un-monitors anything.
struct CurationTarget: Hashable {
    enum Kind: String { case item, scan }
    let kind: Kind
    let key: String

    static func item(_ id: String) -> Self { Self(kind: .item, key: id) }
    static func scan(_ key: String) -> Self { Self(kind: .scan, key: key) }

    var storageKey: String { "\(kind.rawValue):\(key)" }
}

struct CurationStore {
    static let namesKey = "curation.names"
    static let hiddenKey = "curation.hidden"
    /// Starred rows, shown in Favorites on top; same storage keys as hidden.
    static let favoritesKey = "curation.favorites"
    static let showSystemKey = "discovery.showSystem"
    static let maximumNameLength = 64

    let defaults: UserDefaults

    var names: [String: String] { defaults.object(forKey: Self.namesKey) as? [String: String] ?? [:] }
    var hidden: Set<String> { Set(defaults.object(forKey: Self.hiddenKey) as? [String] ?? []) }
    var favorites: Set<String> { Set(defaults.object(forKey: Self.favoritesKey) as? [String] ?? []) }

    func name(_ target: CurationTarget) -> String? { names[target.storageKey] }
    func isHidden(_ target: CurationTarget) -> Bool { hidden.contains(target.storageKey) }
    func isFavorite(_ target: CurationTarget) -> Bool { favorites.contains(target.storageKey) }

    /// A display name is one line of plain text: trimmed, bounded, no control
    /// characters and nothing credential-shaped. nil clears the override.
    static func normalizedName(_ raw: String?) -> String?? {
        guard let raw else { return .some(nil) }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .some(nil) }
        guard trimmed.count <= maximumNameLength,
              !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              ControlSafety.safeLabel(trimmed) else { return nil }
        return .some(trimmed)
    }

    /// Returns false (and stores nothing) for an unacceptable name.
    @discardableResult
    func rename(_ target: CurationTarget, to raw: String?) -> Bool {
        guard let normalized = Self.normalizedName(raw) else { return false }
        var all = names
        all[target.storageKey] = normalized
        defaults.set(all, forKey: Self.namesKey)
        return true
    }

    func setHidden(_ target: CurationTarget, _ hide: Bool) {
        var all = hidden
        if hide { all.insert(target.storageKey) } else { all.remove(target.storageKey) }
        defaults.set(all.sorted(), forKey: Self.hiddenKey)
    }

    /// Display only, like hiding: a star never changes what is monitored.
    func setFavorite(_ target: CurationTarget, _ favorite: Bool) {
        var all = favorites
        if favorite { all.insert(target.storageKey) } else { all.remove(target.storageKey) }
        defaults.set(all.sorted(), forKey: Self.favoritesKey)
    }

    /// #32: a TCP listener bound to one address got an address-bearing scan
    /// key. A name, hide or star saved under its old port-only key moves to
    /// every row of `discovery` that key stood for, unless a current row
    /// (a wildcard listener) still has that key itself. Rows not in this
    /// scan keep theirs until they are seen. Writes only when something moved.
    func migrateLegacyScanKeys(_ discovery: [DiscoveredService]) {
        let current = Set(discovery.map(\.id))
        var moves: [String: [String]] = [:]
        for row in discovery {
            guard let legacy = ServiceDiscoveryScanner.legacyListenerKey(row), !current.contains(legacy) else { continue }
            moves[CurationTarget.scan(legacy).storageKey, default: []].append(CurationTarget.scan(row.id).storageKey)
        }
        var names = self.names, hidden = self.hidden, favorites = self.favorites
        let before = (names, hidden, favorites)
        for (old, new) in moves {
            if let name = names.removeValue(forKey: old) { for key in new where names[key] == nil { names[key] = name } }
            if hidden.remove(old) != nil { hidden.formUnion(new) }
            if favorites.remove(old) != nil { favorites.formUnion(new) }
        }
        if names != before.0 { defaults.set(names, forKey: Self.namesKey) }
        if hidden != before.1 { defaults.set(hidden.sorted(), forKey: Self.hiddenKey) }
        if favorites != before.2 { defaults.set(favorites.sorted(), forKey: Self.favoritesKey) }
    }
}

/// A scan result as the owner sees it: their name for it, hidden or not, and
/// whether it is already in their list.
struct CuratedDiscovery: Identifiable, Hashable {
    let item: DiscoveredService
    let displayName: String
    let renamed: Bool
    let hidden: Bool
    let inList: Bool
    var favorite = false
    var id: String { item.id }
}

enum DiscoveryCuration {
    static func curate(_ items: [DiscoveredService], store: CurationStore,
                       manifests: [ServiceManifest]) -> [CuratedDiscovery] {
        let names = store.names
        let hidden = store.hidden
        let favorites = store.favorites
        let shownAs = displayedItemIDs(discovery: items, manifests: manifests)
        return items.map { item in
            let target = CurationTarget.scan(item.id)
            let custom = names[target.storageKey]
            // A row already in the list is shown as that item, so it reads
            // the item's star too.
            let shown = shownAs[item.id]
            return CuratedDiscovery(item: item, displayName: custom ?? item.name, renamed: custom != nil,
                                    hidden: hidden.contains(target.storageKey),
                                    inList: shown != nil,
                                    favorite: favorites.contains(target.storageKey)
                                        || (shown.map { favorites.contains(CurationTarget.item($0).storageKey) } ?? false))
        }
    }

    /// The list item that stands for a scan row once it is in the list
    /// (`displayedItemIDs`). nil: the row is not in the list, so it is shown
    /// as itself. `discovery` is the whole scan the row belongs to: which
    /// listener a health check reaches depends on the other rows (#32).
    static func displayedItemID(for item: DiscoveredService, manifests: [ServiceManifest],
                                discovery: [DiscoveredService]) -> String? {
        let rows = discovery.contains { $0.id == item.id } ? discovery : discovery + [item]
        return displayedItemIDs(discovery: rows, manifests: manifests)[item.id]
    }

    /// Scan key → the list item that stands for that row, for every row
    /// already in the list: the manifest made from this row (Add from scan),
    /// else the first item that watches the same launchd job or whose health
    /// check reaches this very listener (`reachedRow`, address and port).
    static func displayedItemIDs(discovery: [DiscoveredService], manifests: [ServiceManifest]) -> [String: String] {
        let reached = manifests.map { reachedRow($0, in: discovery)?.id }
        var result: [String: String] = [:]
        for row in discovery {
            let made = manifestID(for: row)
            if manifests.contains(where: { $0.id == made }) {
                result[row.id] = made
            } else if let index = manifests.indices.first(where: { watches(manifests[$0], row, reached: reached[$0]) }) {
                result[row.id] = manifests[index].id
            }
        }
        return result
    }

    /// Curation storage keys of the stars that are visible: the stored stars,
    /// plus `item:<id>` for every in-list scan row whose own star was set
    /// before an item replaced it.
    static func effectiveFavorites(_ favorites: Set<String>, discovery: [DiscoveredService],
                                   manifests: [ServiceManifest]) -> Set<String> {
        var result = favorites
        let shownAs = displayedItemIDs(discovery: discovery, manifests: manifests)
        for row in discovery where favorites.contains(CurationTarget.scan(row.id).storageKey) {
            if let id = shownAs[row.id] { result.insert(CurationTarget.item(id).storageKey) }
        }
        return result
    }

    /// Where a favorite/unfavorite lands: a scan key whose row is shown as a
    /// list item means that item; anything else is itself.
    static func favoriteTarget(_ target: CurationTarget, discovery: [DiscoveredService],
                               manifests: [ServiceManifest]) -> CurationTarget {
        guard target.kind == .scan, let row = discovery.first(where: { $0.id == target.key }),
              let id = displayedItemID(for: row, manifests: manifests, discovery: discovery) else { return target }
        return .item(id)
    }

    /// The default view: no system rows, nothing hidden, nothing already added.
    static func visible(_ rows: [CuratedDiscovery], showSystem: Bool, showHidden: Bool,
                        showInList: Bool = false, search: String = "") -> [CuratedDiscovery] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return rows.filter { row in
            (showSystem || !row.item.system) && (showHidden || !row.hidden) && (showInList || !row.inList)
                && (query.isEmpty || searchText(row).contains(query))
        }
    }

    static func searchText(_ row: CuratedDiscovery) -> String {
        let item = row.item
        return ([row.displayName, item.name, item.process, item.app, item.launchdLabel, item.group.displayName]
            .compactMap { $0 } + item.endpoints.flatMap { [$0.label, ":\($0.port)"] })
            .joined(separator: " ").lowercased()
    }

    /// Already monitored: a manifest made from this scan key, the same
    /// launchd job, or a manifest whose health check reaches this very
    /// listener (#32: address and port, see `reachedRow`).
    static func inList(_ item: DiscoveredService, manifests: [ServiceManifest], discovery: [DiscoveredService]) -> Bool {
        displayedItemID(for: item, manifests: manifests, discovery: discovery) != nil
    }

    /// `reached`: the id of `reachedRow(m, …)` in the same scan.
    private static func watches(_ m: ServiceManifest, _ row: DiscoveredService, reached: String?) -> Bool {
        if m.id == manifestID(for: row) { return true }
        if let label = row.launchdLabel, m.launchd?.label == label { return true }
        return reached == row.id
    }

    /// The port a list item's health check uses, if any.
    static func healthPort(_ m: ServiceManifest) -> Int? {
        switch m.healthcheck.type {
        case .tcp: return m.healthcheck.port
        case .http: return HealthCheck.port(fromURL: m.healthcheck.url)
        default: return nil
        }
    }

    /// The scan row a list item's health check reaches (#32): the TCP
    /// listener bound to exactly that address and port, else a wildcard
    /// listener on the port (it owns the port on every address of this Mac).
    /// A listener on another address of the same port is another program.
    /// The tcp host defaults to 127.0.0.1, as the probe does.
    static func reachedRow(_ m: ServiceManifest, in discovery: [DiscoveredService]) -> DiscoveredService? {
        guard let port = healthPort(m) else { return nil }
        let rawHost: String?
        switch m.healthcheck.type {
        case .tcp: rawHost = m.healthcheck.host ?? "127.0.0.1"
        default: rawHost = m.healthcheck.url.flatMap(URLComponents.init(string:))?.host
        }
        guard let host = rawHost.map(hostKey) else { return nil }
        func listens(_ row: DiscoveredService, wildcard: Bool) -> Bool {
            row.tcpEndpoints.contains { endpoint in
                endpoint.port == port && endpoint.isWildcard == wildcard
                    && (wildcard || sameHost(hostKey(endpoint.address), host))
            }
        }
        return discovery.first { listens($0, wildcard: false) } ?? discovery.first { listens($0, wildcard: true) }
    }

    /// Lower case, no IPv6 brackets, numeric IPs by address (`::1` is
    /// `0:0:0:0:0:0:0:1`), a wildcard health host is the loopback.
    private static func hostKey(_ raw: String) -> String { EndpointHost.key(raw) }

    /// `localhost` is either loopback address.
    private static func sameHost(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let loopback: Set<String> = ["127.0.0.1", "::1", "localhost"]
        return (a == "localhost" && loopback.contains(b)) || (b == "localhost" && loopback.contains(a))
    }

    static func manifestID(for item: DiscoveredService) -> String { "scan.\(item.id)" }

    /// What a list item's Open in Browser menu entry opens (#32): the
    /// manifest's own address (an authored `open_url`, else its health
    /// check's address), else the scan row's page. nil: no entry.
    static func openURL(for manifest: ServiceManifest, scanPageURL: String?) -> URL? {
        manifest.browserURL ?? scanPageURL.flatMap(URL.init(string:))
    }

    /// The automatic view (#28): every list item in its section (the section
    /// of the scan row it watches, else by `SectionRules` on its own names
    /// and port) plus every scan result that is not already in the list.
    static func automaticEntries(managed: [(manifest: ServiceManifest, name: String, hidden: Bool)],
                                 discovery: [CuratedDiscovery], favorites: Set<String>) -> [AutomaticEntry] {
        let rows = discovery.map(\.item)
        let items = managed.map { row -> AutomaticItemInput in
            let m = row.manifest
            // The row this item watches (#32: never another program that
            // merely shares the port): it lends its section and Open link.
            let reached = reachedRow(m, in: rows)?.id
            let match = rows.first { watches(m, $0, reached: reached) }.map { ($0.section, $0.pageURL) }
            return AutomaticItemInput(id: m.id, name: row.name, hidden: row.hidden,
                                      names: [row.name, m.name, m.id, m.category, m.launchd?.label, m.observe?.process],
                                      port: healthPort(m), match: match)
        }
        let scans = discovery.map { row in
            AutomaticScanInput(key: row.item.id, name: row.displayName, section: row.item.section, hidden: row.hidden,
                               firstPort: row.item.ports.first, pageURL: row.item.pageURL, inList: row.inList)
        }
        let shownFavorites = effectiveFavorites(favorites, discovery: rows, manifests: managed.map(\.manifest))
        return AutomaticLayout.entries(items: items, scans: scans, favorites: shownFavorites)
    }

    /// A read-only monitored item for a scan result. A user launchd job keeps
    /// its label (control can later go through launchd, only after explicit
    /// opt-in); anything else is observe-only with no control channel at all.
    static func manifest(for item: DiscoveredService, name: String) -> ServiceManifest? {
        let health: HealthCheck
        let label = item.launchdLabel.flatMap { Services.launchdLabelAllowed($0) ? $0 : nil }
        if let endpoint = healthEndpoint(item) {
            health = HealthCheck(type: .tcp, host: healthHost(endpoint), port: endpoint.port,
                                 intervalSeconds: 5, timeoutSeconds: 2)
        } else if label != nil {
            health = HealthCheck(type: .launchd)
        } else if let process = item.process {
            // argv[0]'s basename: the command line starts with the program path.
            let escaped = NSRegularExpression.escapedPattern(for: process)
            health = HealthCheck(type: .pgrep, patterns: ["(^|/)\(escaped)( |$)"], requireAll: true)
        } else {
            return nil
        }
        return ServiceManifest(
            id: manifestID(for: item), name: name, category: category(for: item),
            command: "", launchd: label.map { LaunchdJob(label: $0) },
            observe: label == nil ? ObserveOnly(process: item.process) : nil,
            mode: .cooperative, healthcheck: health)
    }

    /// Loopback first, then wildcard binds (reachable on loopback), then any.
    static func healthEndpoint(_ item: DiscoveredService) -> DiscoveredEndpoint? {
        let tcp = item.tcpEndpoints.sorted { $0.port < $1.port }
        return tcp.first(where: \.isLoopback)
            ?? tcp.first { ["*", "0.0.0.0", "::"].contains($0.address) }
            ?? tcp.first
    }

    static func healthHost(_ endpoint: DiscoveredEndpoint) -> String {
        switch endpoint.address {
        case "*", "0.0.0.0", "localhost": return "127.0.0.1"
        case "::": return "::1"
        default: return endpoint.address
        }
    }

    static func category(for item: DiscoveredService) -> String? {
        let text = [item.name, item.process, item.app, item.launchdLabel].compactMap { $0?.lowercased() }.joined(separator: " ")
        switch item.group {
        case .bots:
            if text.contains("hermes") { return "Hermes Gateways" }
            if text.contains("telegram") { return "Telegram Bots" }
            return "Bots & Gateways"
        case .web: return "Servers"
        case .other: return nil
        }
    }
}

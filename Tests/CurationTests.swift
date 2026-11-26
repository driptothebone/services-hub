import Foundation

// Pure curation/manifest checks: scan item → read-only manifest, decode fences
// for the observe-only kind and launchd healthcheck, rename/hide rules and the
// sheet's filters. No scan, launchctl call or process control is performed.
@main
struct CurationTests {
    static var failures: [String] = []
    static var checks = 0
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        if !condition() { failures.append(message) }
    }

    static func item(_ key: String, name: String, group: DiscoveryGroup = .web, system: Bool = false,
                     endpoints: [DiscoveredEndpoint] = [], process: String? = nil, label: String? = nil,
                     pageURL: String? = nil) -> DiscoveredService {
        DiscoveredService(id: key, name: name, source: "fixture", classification: .observationOnly, reason: "fixture",
                          group: group, system: system, endpoints: endpoints, pid: 4242, process: process,
                          launchdLabel: label, pageURL: pageURL)
    }

    /// A listener row keyed as the scanner keys it.
    static func listener(_ process: String, _ endpoints: [DiscoveredEndpoint], pageURL: String? = nil) -> DiscoveredService {
        item(ServiceDiscoveryScanner.listenerKey(first: endpoints[0], process: process), name: process,
             endpoints: endpoints, process: process, pageURL: pageURL)
    }

    static func observed(_ id: String, _ health: HealthCheck) -> ServiceManifest {
        ServiceManifest(id: id, name: id, command: "", observe: ObserveOnly(process: "x"), mode: .cooperative, healthcheck: health)
    }

    /// #32: a listening endpoint is its address and port. The reviewer's
    /// replay of PR #29 pass 2 plus wildcard, IPv6, display and migration.
    static func endpointIdentity() {
        let tcp = { (address: String, port: Int) in DiscoveredEndpoint(proto: "tcp", address: address, port: port) }
        let (defaults, suite) = ThrowawayDefaults.make("ServicesHubCurationTests.endpoint")
        defer { ThrowawayDefaults.remove(suite) }
        let store = CurationStore(defaults: defaults)

        // Replay: a dashboard on 127.0.0.1:8080 and an API on 127.0.0.2:8080;
        // the list item watches the API. Both scan orders, TCP and HTTP checks.
        let dashboard = listener("node", [tcp("127.0.0.1", 8080)], pageURL: "http://127.0.0.1:8080/")
        let api = listener("python3", [tcp("127.0.0.2", 8080)])
        expect(dashboard.section == .dashboards && api.section == .servers, "replay fixture: the scan already tells them apart")
        for health in [HealthCheck(type: .tcp, host: "127.0.0.2", port: 8080), HealthCheck(type: .http, url: "http://127.0.0.2:8080/health")] {
            let watched = observed("org.example.api", health)
            for scan in [[dashboard, api], [api, dashboard]] {
                let kind = "\(health.type.rawValue), \(scan.map(\.id))"
                let rows = DiscoveryCuration.curate(scan, store: store, manifests: [watched])
                expect(rows.first { $0.id == dashboard.id }?.inList == false, "the dashboard on .1 is not the API's row (\(kind))")
                expect(rows.first { $0.id == api.id }?.inList == true, "the API's own row is in the list (\(kind))")
                let entries = DiscoveryCuration.automaticEntries(managed: [(manifest: watched, name: "API", hidden: false)],
                                                                 discovery: rows, favorites: [])
                let apiEntry = entries.first { $0.ref == .item(watched.id) }
                expect(apiEntry?.section == .servers && apiEntry?.pageURL == nil, "the API keeps its own section and no Open link (\(kind))")
                let shownDashboard = entries.first { $0.ref == .scan(dashboard.id) }
                expect(shownDashboard?.section == .dashboards && shownDashboard?.pageURL == "http://127.0.0.1:8080/",
                       "the dashboard stays visible with its own link (\(kind))")
                expect(entries.count == 2, "two programs, two rows (\(kind))")
                expect(DiscoveryCuration.favoriteTarget(.scan(dashboard.id), discovery: scan, manifests: [watched]) == .scan(dashboard.id),
                       "a star on the dashboard never lands on the API (\(kind))")
                expect(DiscoveryCuration.effectiveFavorites([CurationTarget.scan(dashboard.id).storageKey], discovery: scan, manifests: [watched])
                       == [CurationTarget.scan(dashboard.id).storageKey], "the dashboard's star does not show on the API (\(kind))")
                expect(DiscoveryCuration.favoriteTarget(.scan(api.id), discovery: scan, manifests: [watched]) == .item(watched.id),
                       "the API's own scan key still resolves to its item (\(kind))")
            }
        }
        // An item that really watches .1 still inherits the dashboard.
        let dashboardItem = observed("org.example.dash", HealthCheck(type: .tcp, host: "127.0.0.1", port: 8080))
        let dashEntries = DiscoveryCuration.automaticEntries(
            managed: [(manifest: dashboardItem, name: "Dash", hidden: false)],
            discovery: DiscoveryCuration.curate([api, dashboard], store: store, manifests: [dashboardItem]), favorites: [])
        let dashEntry = dashEntries.first { $0.ref == .item(dashboardItem.id) }
        expect(dashEntry?.section == .dashboards && dashEntry?.pageURL == "http://127.0.0.1:8080/", "a matching .1 item inherits its dashboard")
        expect(dashEntries.contains { $0.ref == .scan(api.id) } && !dashEntries.contains { $0.ref == .scan(dashboard.id) },
               "the API row stays, the watched dashboard row is the item")

        // Wildcard vs specific: a wildcard listener owns its port on every
        // address, unless another program is bound to that very address.
        let wild = listener("caddy", [tcp("*", 9000)], pageURL: "http://127.0.0.1:9000/")
        let pinned = listener("python3", [tcp("127.0.0.2", 9000)])
        func reached(_ health: HealthCheck, _ scan: [DiscoveredService]) -> String? {
            DiscoveryCuration.reachedRow(observed("x", health), in: scan)?.id
        }
        expect(reached(HealthCheck(type: .tcp, host: "127.0.0.2", port: 9000), [wild, pinned]) == pinned.id, "the specific bind wins its address")
        expect(reached(HealthCheck(type: .tcp, host: "127.0.0.2", port: 9000), [wild]) == wild.id, "alone, the wildcard owns every address")
        expect(reached(HealthCheck(type: .tcp, host: "127.0.0.1", port: 9000), [pinned, wild]) == wild.id, "another address goes to the wildcard")
        expect(reached(HealthCheck(type: .tcp, port: 9000), [pinned, wild]) == wild.id, "the default host is 127.0.0.1")
        expect(reached(HealthCheck(type: .tcp, host: "127.0.0.3", port: 9000), [pinned]) == nil, "a different address of the same port is not a match")
        expect(reached(HealthCheck(type: .tcp, host: "127.0.0.2", port: 9001), [wild, pinned]) == nil, "a different port is not a match")
        let pinnedItem = observed("org.example.pinned", HealthCheck(type: .tcp, host: "127.0.0.2", port: 9000))
        let wildRows = DiscoveryCuration.curate([wild, pinned], store: store, manifests: [pinnedItem])
        expect(wildRows.first { $0.id == wild.id }?.inList == false && wildRows.first { $0.id == pinned.id }?.inList == true,
               "the wildcard program is not hidden by an item on a specific address")
        expect(!DiscoveryCuration.inList(wild, manifests: [pinnedItem], discovery: [wild, pinned])
               && DiscoveryCuration.inList(wild, manifests: [pinnedItem], discovery: [wild]), "inList asks the whole scan")

        // IPv4 and IPv6 loopback on the same port are two listeners.
        let v4 = listener("node", [tcp("127.0.0.1", 5173)])
        let v6 = listener("vite", [tcp("::1", 5173)])
        expect(reached(HealthCheck(type: .tcp, host: "::1", port: 5173), [v4, v6]) == v6.id, "tcp ::1 reaches the IPv6 listener")
        expect(reached(HealthCheck(type: .http, url: "http://[::1]:5173/"), [v4, v6]) == v6.id, "http [::1] reaches the IPv6 listener")
        expect(reached(HealthCheck(type: .tcp, host: "127.0.0.1", port: 5173), [v6, v4]) == v4.id, "127.0.0.1 reaches the IPv4 listener")
        expect(reached(HealthCheck(type: .http, url: "http://localhost:5173/"), [v6]) == v6.id
               && reached(HealthCheck(type: .http, url: "http://localhost:5173/"), [v4]) == v4.id, "localhost is either loopback")
        expect(reached(HealthCheck(type: .tcp, host: "::1", port: 5173), [listener("node", [tcp("::", 5173)])]) != nil, "an IPv6 wildcard owns ::1")

        // Keys: address and port; wildcard and UDP keys are unchanged.
        let key = ServiceDiscoveryScanner.listenerKey
        expect(key(tcp("127.0.0.1", 8080), "python3") == "port-8080-127-0-0-1-python3", "keys carry the bound address")
        expect(key(tcp("127.0.0.1", 8080), "python3") != key(tcp("127.0.0.2", 8080), "python3"), "same program name, other address: other key")
        expect(key(tcp("*", 8080), "python3") == "port-8080-python3" && key(tcp("::", 8080), "python3") == "port-8080-python3",
               "a wildcard bind keeps its port-only key")
        expect(key(DiscoveredEndpoint(proto: "udp", address: "127.0.0.1", port: 53), "dnsmasq") == "udp-53-dnsmasq", "UDP keys are unchanged")
        expect(key(tcp("::1", 5173), "node") == "port-5173-xx1-node" && key(tcp("a::b:c", 1), "n") != key(tcp("a:b::c", 1), "n"),
               "IPv6 addresses stay distinct")
        let long = [key(tcp("fe80::1234:5678:9abc:def0%en0", 65000), "a-very-long-process-name"),
                    key(tcp("fe80::1234:5678:9abc:def1%en0", 65000), "a-very-long-process-name")]
        expect(long[0] != long[1] && long.allSatisfy { $0.range(of: "^[a-z][a-z0-9-]{0,31}$", options: .regularExpression) != nil },
               "long keys stay bounded public tokens and distinct")
        expect(ServiceDiscoveryScanner.legacyListenerKey(dashboard) == "port-8080-node", "a bound listener knows its pre-#32 key")
        expect(ServiceDiscoveryScanner.legacyListenerKey(wild) == nil, "a wildcard key did not change")
        expect(ServiceDiscoveryScanner.legacyListenerKey(item("job-x", name: "x", endpoints: [tcp("127.0.0.1", 1)], process: "x", label: "x")) == nil,
               "job keys did not change")

        // Display: the address next to the port, unless it is all addresses.
        expect(tcp("127.0.0.2", 8080).displayLabel == "127.0.0.2:8080" && tcp("::1", 5173).displayLabel == "[::1]:5173"
               && tcp("*", 8080).displayLabel == ":8080" && tcp("0.0.0.0", 1).displayLabel == ":1", "rows show the address unless wildcard")

        // Migration on read: names, hides and stars saved under the old
        // port-only key move to every row it stood for, then the old key goes.
        let one = listener("python3", [tcp("127.0.0.1", 7000)])
        let two = listener("python3", [tcp("127.0.0.2", 7000)])
        let old = CurationTarget.scan("port-7000-python3")
        store.rename(old, to: "Old")
        store.setHidden(old, true)
        store.setFavorite(old, true)
        store.rename(.scan(two.id), to: "Kept")
        store.migrateLegacyScanKeys([one, two])
        expect(store.isFavorite(.scan(one.id)) && store.isFavorite(.scan(two.id)) && store.isHidden(.scan(one.id)) && store.isHidden(.scan(two.id)),
               "stars and hides move to every row the old key stood for")
        expect(store.name(.scan(one.id)) == "Old" && store.name(.scan(two.id)) == "Kept", "an old name never overwrites a new one")
        expect(!store.isFavorite(old) && !store.isHidden(old) && store.name(old) == nil, "the old key is removed")
        store.setFavorite(.scan(one.id), false)
        store.migrateLegacyScanKeys([one, two])
        expect(!store.isFavorite(.scan(one.id)), "an unstar after the move sticks")
        let wildOwner = listener("python3", [tcp("*", 7100)])
        let boundTwin = listener("python3", [tcp("127.0.0.1", 7100)])
        store.setFavorite(.scan(wildOwner.id), true)
        store.migrateLegacyScanKeys([wildOwner, boundTwin])
        expect(store.isFavorite(.scan(wildOwner.id)) && !store.isFavorite(.scan(boundTwin.id)), "a key a wildcard row still owns stays with it")
        store.setFavorite(.scan("port-7200-node"), true)
        store.migrateLegacyScanKeys([one, two])
        expect(store.isFavorite(.scan("port-7200-node")), "a row not in this scan keeps its old key until it is seen")
        let snapshot = (store.names, store.hidden, store.favorites)
        store.migrateLegacyScanKeys([one, two, wildOwner, boundTwin])
        expect(store.names == snapshot.0 && store.hidden == snapshot.1 && store.favorites == snapshot.2, "nothing to move: nothing changes")
    }

    /// #32 review pass 1: equal numeric IPv6 literals are one endpoint, and the
    /// row menu's Open in Browser address is the watched address.
    static func ipv6AndOpenLink() {
        let tcp = { (address: String, port: Int) in DiscoveredEndpoint(proto: "tcp", address: address, port: port) }
        let (defaults, suite) = ThrowawayDefaults.make("ServicesHubCurationTests.ipv6")
        defer { ThrowawayDefaults.remove(suite) }
        let store = CurationStore(defaults: defaults)

        // Spelling of an address never decides identity; DNS is not involved.
        for same in [["::1", "0:0:0:0:0:0:0:1"], ["::1", "0000:0000:0000:0000:0000:0000:0000:0001"], ["::1", "[0:0:0:0:0:0:0:1]"],
                     ["fe80::a:0:0:1", "FE80:0:0:0:A:0:0:1"], ["::", "0:0:0:0:0:0:0:0"], ["127.0.0.1", "127.0.0.1"]] {
            expect(EndpointHost.key(same[0]) == EndpointHost.key(same[1]), "\(same) is one address")
        }
        expect(EndpointHost.key("::1") != EndpointHost.key("::2") && EndpointHost.key("::1") != EndpointHost.key("127.0.0.1"),
               "different addresses stay different")
        expect(EndpointHost.canonicalIP("example.com") == nil && EndpointHost.key("Example.COM") == "example.com", "a host name is only lower-cased")
        expect(EndpointHost.key("fe80::1%en0") == EndpointHost.key("FE80:0:0:0:0:0:0:1%en0") && EndpointHost.key("fe80::1%en0") == "fe80::1%en0",
               "a scoped IPv6 address compares by address and keeps its zone")
        expect(EndpointHost.key("fe80::1%en0") != EndpointHost.key("fe80::1%en1") && EndpointHost.key("fe80::1%en0") != EndpointHost.key("fe80::1"),
               "a different zone, or no zone, is another endpoint")
        expect(EndpointHost.canonicalIP("127.0.0.1%en0") == nil && EndpointHost.canonicalIP("fe80::1%") == nil
               && EndpointHost.canonicalIP("fe80::1%en0%en1") == nil, "malformed scopes are not addresses")
        expect(EndpointHost.isWildcard("0:0:0:0:0:0:0:0") && EndpointHost.isWildcard("[::]") && EndpointHost.isWildcard("*")
               && !EndpointHost.isWildcard("::1"), "wildcard in any spelling")

        // The reviewer's probe: a dashboard on ::1:5173, the health check on
        // the same address spelled compressed or expanded, TCP or HTTP, and
        // the scan's own spelling expanded too.
        let healths: [(String, HealthCheck)] = [
            ("tcp compressed", HealthCheck(type: .tcp, host: "::1", port: 5173)),
            ("tcp expanded", HealthCheck(type: .tcp, host: "0:0:0:0:0:0:0:1", port: 5173)),
            ("tcp padded", HealthCheck(type: .tcp, host: "0000:0000:0000:0000:0000:0000:0000:0001", port: 5173)),
            ("tcp bracketed", HealthCheck(type: .tcp, host: "[0:0:0:0:0:0:0:1]", port: 5173)),
            ("http compressed", HealthCheck(type: .http, url: "http://[::1]:5173/health")),
            ("http expanded", HealthCheck(type: .http, url: "http://[0:0:0:0:0:0:0:1]:5173/health")),
        ]
        for scanAddress in ["::1", "0:0:0:0:0:0:0:1"] {
            let dash = listener("node", [tcp(scanAddress, 5173)], pageURL: "http://[::1]:5173/")
            for (kind, health) in healths {
                let label = "scan \(scanAddress), \(kind)"
                let watched = observed("org.example.dash", health)
                let rows = DiscoveryCuration.curate([dash], store: store, manifests: [watched])
                expect(rows.first?.inList == true, "the scan row is the watched item (\(label))")
                expect(DiscoveryCuration.reachedRow(watched, in: [dash])?.id == dash.id, "the check reaches the listener (\(label))")
                let entries = DiscoveryCuration.automaticEntries(managed: [(manifest: watched, name: "Dash", hidden: false)],
                                                                 discovery: rows, favorites: [])
                expect(entries.count == 1 && entries.first?.ref == .item(watched.id), "one row, not two (\(label))")
                expect(entries.first?.section == .dashboards && entries.first?.pageURL == "http://[::1]:5173/",
                       "the item inherits the dashboard section and link (\(label))")
                let starKey = CurationTarget.scan(dash.id).storageKey
                expect(DiscoveryCuration.effectiveFavorites([starKey], discovery: [dash], manifests: [watched])
                       .contains(CurationTarget.item(watched.id).storageKey), "a scan star transfers to the item (\(label))")
                let starred = DiscoveryCuration.automaticEntries(managed: [(manifest: watched, name: "Dash", hidden: false)],
                                                                 discovery: DiscoveryCuration.curate([dash], store: store, manifests: [watched]),
                                                                 favorites: [starKey])
                expect(starred.count == 1 && starred.first?.favorite == true, "the item shows the star (\(label))")
                expect(DiscoveryCuration.favoriteTarget(.scan(dash.id), discovery: [dash], manifests: [watched]) == .item(watched.id),
                       "starring the scan row stars the item (\(label))")
            }
            // Another address, another port, another family: not the same row.
            for other in [HealthCheck(type: .tcp, host: "0:0:0:0:0:0:0:2", port: 5173), HealthCheck(type: .tcp, host: "0:0:0:0:0:0:0:1", port: 5174),
                          HealthCheck(type: .tcp, host: "127.0.0.1", port: 5173)] {
                let rows = DiscoveryCuration.curate([dash], store: store, manifests: [observed("org.example.other", other)])
                expect(rows.first?.inList == false, "not the same endpoint: \(other.host ?? "") \(other.port ?? 0) (scan \(scanAddress))")
            }
        }
        // An IPv6 wildcard listener owns ::1 whatever the health host's spelling.
        let wild = listener("node", [tcp("::", 5200)])
        expect(DiscoveryCuration.reachedRow(observed("w", HealthCheck(type: .tcp, host: "0:0:0:0:0:0:0:1", port: 5200)), in: [wild])?.id == wild.id,
               "a wildcard owns the expanded loopback")
        expect(DiscoveryCuration.reachedRow(observed("w", HealthCheck(type: .tcp, host: "0:0:0:0:0:0:0:0", port: 5200)), in: [wild])?.id == wild.id,
               "an expanded wildcard health host reaches the wildcard")

        // The row menu's Open in Browser: the final URL, through the same
        // curation the menu uses, for a watched .1 / .2 / ::1 endpoint.
        let dashboard = listener("node", [tcp("127.0.0.1", 8080)], pageURL: "http://127.0.0.1:8080/")
        let api = listener("python3", [tcp("127.0.0.2", 8080)])
        let v6dash = listener("vite", [tcp("::1", 5173)], pageURL: "http://[::1]:5173/")
        let scan = [dashboard, api, v6dash]
        func menuURL(_ manifest: ServiceManifest) -> String? {
            let rows = DiscoveryCuration.curate(scan, store: store, manifests: [manifest])
            let entries = DiscoveryCuration.automaticEntries(managed: [(manifest: manifest, name: "X", hidden: false)], discovery: rows, favorites: [])
            let entry = entries.first { $0.ref == .item(manifest.id) }
            return DiscoveryCuration.openURL(for: manifest, scanPageURL: entry?.pageURL)?.absoluteString
        }
        func watching(_ health: HealthCheck, openURL: String? = nil) -> ServiceManifest {
            ServiceManifest(id: "open-fixture", name: "Open fixture", openURL: openURL, command: "",
                            observe: ObserveOnly(process: "x"), mode: .cooperative, healthcheck: health)
        }
        expect(menuURL(watching(HealthCheck(type: .tcp, host: "127.0.0.1", port: 8080))) == "http://127.0.0.1:8080/", "tcp .1 opens .1")
        expect(menuURL(watching(HealthCheck(type: .tcp, host: "127.0.0.2", port: 8080))) == "http://127.0.0.2:8080/", "tcp .2 opens .2, not the dashboard's address")
        expect(menuURL(watching(HealthCheck(type: .http, url: "http://127.0.0.2:8080/health"))) == "http://127.0.0.2:8080/", "http .2 opens .2")
        expect(menuURL(watching(HealthCheck(type: .http, url: "http://127.0.0.1:8080/health"))) == "http://127.0.0.1:8080/", "http .1 opens .1")
        for host in ["::1", "0:0:0:0:0:0:0:1", "[::1]", "[0:0:0:0:0:0:0:1]"] {
            expect(menuURL(watching(HealthCheck(type: .tcp, host: host, port: 5173))) == "http://[::1]:5173/", "tcp \(host) opens the IPv6 loopback")
        }
        expect(menuURL(watching(HealthCheck(type: .http, url: "http://[0:0:0:0:0:0:0:1]:5173/health"))) == "http://[0:0:0:0:0:0:0:1]:5173/",
               "http expanded IPv6 opens its own origin (the same address)")
        for host in [nil, "0.0.0.0", "*", "::", "0:0:0:0:0:0:0:0", "localhost"] as [String?] {
            expect(menuURL(watching(HealthCheck(type: .tcp, host: host, port: 9000))) == "http://127.0.0.1:9000/", "tcp \(host ?? "no host") opens the IPv4 loopback")
        }
        expect(menuURL(watching(HealthCheck(type: .tcp, host: "192.168.1.5", port: 9000))) == "http://192.168.1.5:9000/", "a LAN address opens itself")
        expect(menuURL(watching(HealthCheck(type: .tcp, host: "bad host/x", port: 9000))) == nil, "a host that cannot be an address gives no link")
        // Controls: an authored open_url wins over everything automatic.
        for health in [HealthCheck(type: .tcp, host: "127.0.0.2", port: 8080), HealthCheck(type: .tcp, host: "::1", port: 5173),
                       HealthCheck(type: .http, url: "http://127.0.0.2:8080/health")] {
            expect(menuURL(watching(health, openURL: "https://example.com:8443/app?q=1#x")) == "https://example.com:8443/app?q=1#x",
                   "an authored open_url is kept (\(health.type.rawValue) \(health.host ?? health.url ?? ""))")
        }
        // No health address at all: the scan row's page is the link.
        let daemon = watching(HealthCheck(type: .pgrep, patterns: ["x"]))
        expect(DiscoveryCuration.openURL(for: daemon, scanPageURL: "http://127.0.0.1:8080/")?.absoluteString == "http://127.0.0.1:8080/"
               && DiscoveryCuration.openURL(for: daemon, scanPageURL: nil) == nil, "a portless item falls back to the scan page, else no entry")
    }

    static func roundTrip(_ m: ServiceManifest) -> (json: [String: Any], decoded: ServiceManifest?) {
        let data = try! JSONEncoder().encode(m)
        let json = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        return (json, try? JSONDecoder().decode(ServiceManifest.self, from: data))
    }

    static func decodes(_ json: String) -> Bool { (try? JSONDecoder().decode(ServiceManifest.self, from: Data(json.utf8))) != nil }

    static func main() {
        let tcp = { (address: String, port: Int) in DiscoveredEndpoint(proto: "tcp", address: address, port: port) }

        // A user launchd job keeps its label; its port is the healthcheck.
        let gateway = item("job-ai-hermes-gateway-demo", name: "Demo gateway", group: .bots,
                           endpoints: [tcp("127.0.0.1", 8642)], process: "python3", label: "ai.hermes.gateway-demo")
        let gm = DiscoveryCuration.manifest(for: gateway, name: "Demo")!
        expect(gm.id == "scan.job-ai-hermes-gateway-demo" && ControlRequest.safeID(gm.id), "scan manifest ids are public tokens")
        expect(gm.launchd?.label == "ai.hermes.gateway-demo" && gm.observe == nil, "launchd items keep their job")
        expect(gm.resolvedMode == .cooperative && gm.controlChannel == "launchd" && gm.hasControlChannel, "launchd items stay cooperative")
        expect(gm.healthcheck.type == .tcp && gm.healthcheck.port == 8642 && gm.healthcheck.host == "127.0.0.1", "launchd item health uses its port")
        expect(gm.category == "Hermes Gateways" && gm.name == "Demo", "Hermes rows land in their card with the owner's name")
        let (gjson, gdecoded) = roundTrip(gm)
        expect(gjson["command"] == nil && gjson["stop"] == nil && gdecoded?.launchd?.label == gm.launchd?.label, "launchd scan manifest omits command and round-trips")

        // A portless launchd job is watched through launchd itself.
        let bot = item("job-com-example-bot", name: "com.example.bot", group: .bots, label: "com.example.bot")
        let bm = DiscoveryCuration.manifest(for: bot, name: "Bot")!
        expect(bm.healthcheck.type == .launchd && bm.kind == .daemon, "portless jobs use the launchd healthcheck")
        expect(roundTrip(bm).decoded?.healthcheck.type == .launchd, "launchd healthcheck round-trips")

        // Anything else is observe-only: no command, no job, no switch, no control.
        let web = item("port-8080-python3-12", name: "python3.12", endpoints: [tcp("*", 8080), tcp("::1", 8080)], process: "python3.12")
        let wm = DiscoveryCuration.manifest(for: web, name: "Open WebUI")!
        expect(wm.observe == ObserveOnly(process: "python3.12") && wm.launchd == nil && wm.switchControl == nil, "plain listeners are observe-only")
        expect(!wm.hasControlChannel && wm.controlChannel == "none" && wm.resolvedMode == .cooperative, "observe-only has no control channel")
        expect(wm.healthcheck.host == "::1" || wm.healthcheck.host == "127.0.0.1", "health host is reachable locally")
        expect(DiscoveryCuration.healthHost(tcp("*", 1)) == "127.0.0.1" && DiscoveryCuration.healthHost(tcp("::", 1)) == "::1", "wildcard binds probe loopback")
        let (wjson, wdecoded) = roundTrip(wm)
        expect(wjson["command"] == nil && wdecoded?.observe?.process == "python3.12", "observe manifest omits command and round-trips")
        expect(wm.category == "Servers", "web listeners land in Servers")

        // Apple labels never become a launchd control channel.
        let apple = item("job-com-apple-x", name: "x", system: true, endpoints: [tcp("127.0.0.1", 7000)], process: "ControlCenter", label: "com.apple.x")
        let am = DiscoveryCuration.manifest(for: apple, name: "AirPlay")!
        expect(am.launchd == nil && am.observe != nil, "system items can be tracked, only read-only")

        // UDP-only, no job: pgrep on argv[0]'s basename, regex-escaped.
        let udp = item("udp-5353-my-d-mon", name: "my.d+mon", group: .other, endpoints: [DiscoveredEndpoint(proto: "udp", address: "*", port: 5353)], process: "my.d+mon")
        let um = DiscoveryCuration.manifest(for: udp, name: "Daemon")!
        expect(um.healthcheck.type == .pgrep && um.healthcheck.patterns == ["(^|/)my\\.d\\+mon( |$)"], "pgrep pattern escapes the process name")
        expect(DiscoveryCuration.manifest(for: item("x", name: "x"), name: "x") == nil, "nothing to watch → no manifest")

        // Decode fences: old builds and hand edits cannot smuggle a command in.
        expect(!decodes(#"{"id":"a","name":"a","observe":{},"command":"/bin/echo","healthcheck":{"type":"tcp","port":1}}"#), "observe + command is refused")
        expect(!decodes(#"{"id":"a","name":"a","observe":{},"launchd":{"label":"x"},"healthcheck":{"type":"tcp","port":1}}"#), "observe + launchd is refused")
        expect(!decodes(#"{"id":"a","name":"a","command":"/bin/echo","healthcheck":{"type":"launchd"}}"#), "launchd healthcheck needs a launchd block")
        expect(decodes(#"{"id":"a","name":"a","observe":{"process":"node"},"healthcheck":{"type":"tcp","port":1}}"#), "observe-only manifests decode")

        // Already in the list: same job, same scan id, or the same TCP port.
        let existing = [
            ServiceManifest(id: "org.example.api", name: "API", command: "/usr/bin/true", healthcheck: HealthCheck(type: .http, url: "http://127.0.0.1:8080/health")),
            gm,
        ]
        expect(DiscoveryCuration.inList(web, manifests: existing, discovery: [web]), "matching health port counts as in the list")
        expect(DiscoveryCuration.inList(gateway, manifests: [ServiceManifest(id: "x", name: "x", command: "", launchd: LaunchdJob(label: "ai.hermes.gateway-demo"), healthcheck: HealthCheck(type: .launchd))], discovery: [gateway]), "same launchd label counts")
        expect(!DiscoveryCuration.inList(bot, manifests: existing, discovery: [bot]), "unrelated items are not in the list")

        // Rename/hide: display only, normalised, credential-shaped names refused.
        let (defaults, suite) = ThrowawayDefaults.make("ServicesHubCurationTests")
        defer { ThrowawayDefaults.remove(suite) }
        let store = CurationStore(defaults: defaults)
        expect(store.rename(.scan(web.id), to: "  Open WebUI  ") && store.name(.scan(web.id)) == "Open WebUI", "names are trimmed and stored")
        expect(!store.rename(.scan(web.id), to: "api_key=abc123"), "credential-shaped names are refused")
        expect(!store.rename(.scan(web.id), to: "two\nlines"), "control characters are refused")
        expect(!store.rename(.scan(web.id), to: String(repeating: "x", count: 65)), "names are bounded")
        expect(store.name(.scan(web.id)) == "Open WebUI", "a refused rename keeps the previous name")
        expect(store.rename(.item("org.example.api"), to: "My API") && store.name(.item("org.example.api")) == "My API", "list items rename by id")
        expect(store.name(.scan("org.example.api")) == nil, "item and scan namespaces never collide")
        expect(store.rename(.scan(web.id), to: nil) && store.name(.scan(web.id)) == nil, "nil clears a rename")
        store.setHidden(.scan(bot.id), true)
        expect(store.isHidden(.scan(bot.id)) && !store.isHidden(.item(bot.id)), "hide is per target")

        // The sheet's default view: no system, hidden or already-added rows.
        store.rename(.scan(udp.id), to: "mDNS helper")
        let rows = DiscoveryCuration.curate([web, gateway, bot, apple, udp], store: store, manifests: existing)
        let shown = DiscoveryCuration.visible(rows, showSystem: false, showHidden: false)
        expect(shown.map(\.id) == [udp.id], "default view drops system, hidden and in-list rows")
        expect(rows.first { $0.id == udp.id }?.displayName == "mDNS helper", "renames survive a rescan (keyed by scan key)")
        expect(DiscoveryCuration.visible(rows, showSystem: true, showHidden: true, showInList: true).count == 5, "everything is reachable on request")
        expect(DiscoveryCuration.visible(rows, showSystem: true, showHidden: true, showInList: true, search: ":8080").map(\.id) == [web.id], "search matches ports")
        expect(DiscoveryCuration.visible(rows, showSystem: true, showHidden: true, showInList: true, search: "mdns").map(\.id) == [udp.id], "search matches the owner's names")

        // Favorites follow the displayed identity (review pass 1, finding 2): a
        // scan row that became a list item is shown as that item.
        let added = DiscoveryCuration.manifest(for: web, name: "Open WebUI")!
        let unrelated = ServiceManifest(id: "org.example.other", name: "Other", command: "/usr/bin/true",
                                        healthcheck: HealthCheck(type: .tcp, host: "127.0.0.1", port: 9))
        let listed = [unrelated, added]
        expect(DiscoveryCuration.displayedItemID(for: web, manifests: listed, discovery: [web]) == added.id, "an added scan row is shown as its own manifest")
        expect(DiscoveryCuration.displayedItemID(for: web, manifests: [unrelated], discovery: [web]) == nil, "a row not in the list is shown as itself")
        expect(DiscoveryCuration.displayedItemID(for: web, manifests: [existing[0], added], discovery: [web]) == added.id, "the manifest made from the row wins over a same-port item")
        expect(DiscoveryCuration.displayedItemID(for: web, manifests: [existing[0]], discovery: [web]) == "org.example.api", "else the item watching the same port stands for it")
        let starred: Set<String> = [CurationTarget.scan(web.id).storageKey]
        expect(DiscoveryCuration.effectiveFavorites(starred, discovery: [web], manifests: listed) == starred.union([CurationTarget.item(added.id).storageKey]),
               "a star set on the row is shown on the item that replaced it")
        expect(DiscoveryCuration.effectiveFavorites(starred, discovery: [web], manifests: [unrelated]) == starred, "no replacement: nothing moves")
        expect(DiscoveryCuration.favoriteTarget(.scan(web.id), discovery: [web], manifests: listed) == .item(added.id), "favorite <scan key> resolves to the displayed item")
        expect(DiscoveryCuration.favoriteTarget(.scan(web.id), discovery: [web], manifests: [unrelated]) == .scan(web.id), "a visible scan row keeps its own target")
        expect(DiscoveryCuration.favoriteTarget(.scan("port-1-gone"), discovery: [web], manifests: listed) == .scan("port-1-gone"), "an unknown key is left alone")
        expect(DiscoveryCuration.favoriteTarget(.item(added.id), discovery: [web], manifests: listed) == .item(added.id), "item targets are never rewritten")
        let favoriteStore = CurationStore(defaults: defaults)
        favoriteStore.setFavorite(.item(added.id), true)
        let favoriteRows = DiscoveryCuration.curate([web], store: favoriteStore, manifests: listed)
        expect(favoriteRows.first?.favorite == true && favoriteRows.first?.inList == true, "an in-list scan row reads its item's star")
        let layout = DiscoveryCuration.automaticEntries(
            managed: [(manifest: added, name: "Open WebUI", hidden: false)], discovery: favoriteRows, favorites: favoriteStore.favorites)
        expect(layout.count == 1 && layout.first?.ref == .item(added.id) && layout.first?.favorite == true, "the displayed item is starred, once")
        favoriteStore.setFavorite(.item(added.id), false)
        favoriteStore.setFavorite(.scan(web.id), true)
        let carried = DiscoveryCuration.automaticEntries(
            managed: [(manifest: added, name: "Open WebUI", hidden: false)],
            discovery: DiscoveryCuration.curate([web], store: favoriteStore, manifests: listed), favorites: favoriteStore.favorites)
        expect(carried.count == 1 && carried.first?.favorite == true, "a star left on the replaced row still shows on the item")

        endpointIdentity()
        ipv6AndOpenLink()

        if failures.isEmpty { print("CurationTests: PASS (\(checks) checks)") } else { failures.forEach { fputs("FAIL: \($0)\n", stderr) }; exit(1) }
    }
}

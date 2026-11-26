import Foundation

/// What this machine knows about one paired machine (#28 phase 3). The
/// popover and window show it as its own group with the usual sections; its
/// rows are read-only (no on/off over the network in this phase).
struct RemoteMachineState: Equatable, Identifiable {
    enum Status: String, Equatable {
        /// Not asked yet in this session.
        case notYetReached = "not_yet_reached"
        case reachable
        /// No answer: off, asleep, `serve` not running, or not on this network.
        case unreachable
        /// It answered 401: the token was revoked or is wrong.
        case unauthorized
        /// It answered, but not with a scan this version understands.
        case invalidReply = "invalid_reply"
    }

    let machine: PairedMachine
    var status: Status = .notYetReached
    /// The last successful scan's rows; empty unless `status` is reachable.
    var results: [DiscoveredService] = []
    /// When the machine last answered with a scan (this session).
    var lastSeen: Date? = nil
    /// When the remote machine says it scanned.
    var scannedAt: Date? = nil
    var platform: String? = nil

    var id: String { machine.id }

    /// A fetch's outcome. Only a good reply shows rows: an unreachable or
    /// refusing machine is shown as such with its last-seen time, never as an
    /// empty or stale list.
    mutating func apply(_ outcome: RemoteFetchOutcome, at date: Date) {
        switch outcome {
        case .scanned(let response):
            status = .reachable
            results = response.results
            lastSeen = date
            scannedAt = PeerTime.date(response.scannedAt)
            platform = response.platform
        case .unreachable:
            status = .unreachable
            results = []
        case .unauthorized:
            status = .unauthorized
            results = []
        case .invalidReply:
            status = .invalidReply
            results = []
        }
    }

    /// The automatic view's groups for this machine: its scan rows by section
    /// (no favorites, no list items: nothing here is curated or controlled).
    var groups: [AutomaticGroup] {
        guard status == .reachable else { return [] }
        let scans = results.map { row in
            AutomaticScanInput(key: row.id, name: row.name, section: row.section, firstPort: row.ports.first,
                               pageURL: RemoteMachines.openURL(row, machine: machine))
        }
        return AutomaticLayout.groups(AutomaticLayout.entries(items: [], scans: scans, favorites: []), showHidden: false)
    }
}

enum RemoteFetchOutcome: Equatable {
    case scanned(PeerScanResponse)
    case unreachable
    case unauthorized
    case invalidReply
}

enum RemoteMachines {
    /// One scan request to a paired machine. Blocking: call it off the main
    /// thread. `get` is injectable for tests.
    static func fetch(_ machine: PairedMachine, token: String, timeout: TimeInterval = PeerScan.clientTimeout,
                      get: (String, Int, String, [String], TimeInterval) -> Result<PeerHTTP.Reply, PeerHTTP.Failure>
                        = { PeerHTTP.get(host: $0, port: $1, path: $2, headers: $3, timeout: $4) }) -> RemoteFetchOutcome {
        guard PeerToken.isWellFormed(token), PeerNetworkScope.classify(machine.address) != nil else { return .invalidReply }
        switch get(machine.address, machine.port, PeerScan.route, ["Authorization: Bearer \(token)"], timeout) {
        case .failure(.unreachable): return .unreachable
        case .failure(.invalidReply): return .invalidReply
        case .success(let reply): return outcome(reply)
        }
    }

    static func outcome(_ reply: PeerHTTP.Reply) -> RemoteFetchOutcome {
        switch reply.status {
        case 200:
            guard let response = try? JSONDecoder().decode(PeerScanResponse.self, from: Data(reply.body)),
                  response.schema == PeerScan.schema, response.results.count <= ServiceDiscoveryScanner.maximumResults
            else { return .invalidReply }
            return .scanned(response)
        case 401: return .unauthorized
        default: return .invalidReply
        }
    }

    /// Where a remote dashboard opens from HERE. The remote scan says which
    /// of its endpoints served a page (`pageURL`: the address its page check
    /// actually asked). Only that endpoint's own reachability counts, never
    /// another listener on the same port: another bind was not asked and
    /// cannot borrow the proof. From this machine the page is reachable when
    ///
    /// * it is bound to the very address this machine pairs with, or
    /// * it is bound to every address (wildcard) and was verified in the
    ///   family of this machine's address: an IPv4 wildcard says nothing about
    ///   IPv6 and an IPv6 wildcard nothing about IPv4.
    ///
    /// Addresses are compared numerically. A page bound to the remote
    /// loopback, or to a different address, has no Open link here.
    static func openURL(_ row: DiscoveredService, machine: PairedMachine) -> String? {
        guard !row.system, let page = row.pageURL.flatMap(URLComponents.init(string:)), let port = page.port,
              let asked = page.host.flatMap(NumericAddress.init), let viewer = NumericAddress(machine.address)
        else { return nil }
        // The endpoint(s) whose own page-check address is the one that answered.
        let responsible = row.tcpEndpoints.filter { endpoint in
            endpoint.port == port && WebPageProbe.target(address: endpoint.address, port: port)
                .flatMap { NumericAddress($0.host) } == asked
        }
        guard !responsible.isEmpty else { return nil }
        // A bind to one address answers its own address before a wildcard does.
        let specific = responsible.filter { !$0.isWildcard }
        let reachable: Bool
        if specific.isEmpty {
            reachable = asked.isIPv6 == viewer.isIPv6
        } else {
            reachable = specific.contains { NumericAddress($0.address) == viewer }
        }
        guard reachable else { return nil }
        let host = PeerNetworkScope.normalized(machine.address)
        return host.contains(":") ? "http://[\(host)]:\(port)/" : "http://\(host):\(port)/"
    }
}

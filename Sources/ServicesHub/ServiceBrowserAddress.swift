import Foundation

/// Pure address policy; opening is an explicit UI action, never a health probe.
enum ServiceBrowserAddress {
    /// Accept only absolute HTTP(S) addresses, without altering the authored string.
    static func webURL(_ string: String) -> URL? {
        guard string.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              let components = URLComponents(string: string),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.port.map({ (1...65535).contains($0) }) ?? true
        else { return nil }
        return components.url
    }

    /// Health URL origin first; otherwise the lowest TCP port on the health
    /// check's own host (#32: the watched address, not always 127.0.0.1). A
    /// wildcard or missing host is the loopback; nil when the host cannot be
    /// written into an address. Do not infer whether a TCP listener actually
    /// speaks HTTP.
    static func defaultURL(healthURL: String? = nil, tcpHost: String? = nil, tcpPorts: [Int] = []) -> URL? {
        if let healthURL, let url = webURL(healthURL),
           var origin = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            if let host = origin.host, EndpointHost.isWildcard(host) {
                origin.host = "127.0.0.1"
            }
            origin.user = nil
            origin.password = nil
            origin.path = "/"
            origin.query = nil
            origin.fragment = nil
            return origin.url
        }
        guard let port = tcpPorts.filter({ (1...65535).contains($0) }).min(),
              let host = EndpointHost.browserHost(tcpHost) else { return nil }
        return URL(string: host.contains(":") ? "http://[\(host)]:\(port)/" : "http://\(host):\(port)/")
    }
}

/// A listening endpoint's host as an identity (#32): numeric IP literals
/// compare by address, not by spelling (`::1` is `0:0:0:0:0:0:0:1`). Pure
/// string work: no DNS lookup, no network.
enum EndpointHost {
    /// The numeric form of an IPv4 or IPv6 literal (IPv6 compressed, lower
    /// case); nil for anything else, such as a host name. A scoped IPv6
    /// literal keeps its zone: only the address part is parsed
    /// (`FE80:0::1%en0` is `fe80::1%en0`), never the whole string, since
    /// macOS `inet_pton` accepts it and writes the interface index into the
    /// address (`fe80:7::1`) while glibc refuses it.
    static func canonicalIP(_ literal: String) -> String? {
        if let percent = literal.firstIndex(of: "%") {
            let zone = literal[literal.index(after: percent)...]
            guard !zone.isEmpty, !zone.contains("%"),
                  let address = canonicalIP(String(literal[..<percent])), address.contains(":") else { return nil }
            return "\(address)%\(zone)"
        }
        var v4 = in_addr()
        if inet_pton(AF_INET, literal, &v4) == 1 { return text(AF_INET, &v4) }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, literal, &v6) == 1 { return text(AF_INET6, &v6) }
        return nil
    }

    private static func text(_ family: Int32, _ address: UnsafeRawPointer) -> String? {
        var buffer = [CChar](repeating: 0, count: 64)
        guard inet_ntop(family, address, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        return String(cString: buffer)
    }

    /// Lower case, no IPv6 brackets, numeric literals in canonical form.
    static func normalized(_ raw: String) -> String {
        var host = raw.lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return canonicalIP(host) ?? host
    }

    /// Every address of this Mac: `*`, `0.0.0.0` and `::` in any spelling.
    static func isWildcard(_ raw: String) -> Bool {
        ["*", "0.0.0.0", "::"].contains(normalized(raw))
    }

    /// What two hosts are compared by: `normalized`, with a wildcard read as
    /// the loopback it is reachable on (`::` as `::1`).
    static func key(_ raw: String) -> String {
        let host = normalized(raw)
        switch host {
        case "*", "0.0.0.0": return "127.0.0.1"
        case "::": return "::1"
        default: return host
        }
    }

    /// The host an automatic Open address uses for a TCP health check: the
    /// watched host itself; a wildcard, `localhost` or no host as the IPv4
    /// loopback. nil for a host that cannot go into an address, such as a
    /// scoped IPv6 literal (`fe80::1%en0`).
    static func browserHost(_ raw: String?) -> String? {
        guard let raw else { return "127.0.0.1" }
        let host = normalized(raw)
        guard !host.contains("%") else { return nil }
        if isWildcard(host) || host == "localhost" { return "127.0.0.1" }
        if host.contains(":") { return canonicalIP(host) }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-_")
        guard !host.isEmpty, host.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return host
    }
}

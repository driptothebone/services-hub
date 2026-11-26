import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Pairing (#28 phase 3), modelled on Visualizer's peer listener: a machine
/// running `services-hub serve` answers ONE request, a scan of itself, to
/// clients that present a token it issued with `services-hub pair`. It scans
/// only when asked; nothing polls. Pure, Darwin-free and shared by the Mac app
/// (client) and the Linux command (server and client).
enum PeerScan {
    static let schema = "services-hub-peer/1"
    /// The only route. Anything else is 404; any other method 405.
    static let route = "/v1/scan"
    static let defaultPort = 7788
    /// A reply larger than this is refused by the client and never produced by
    /// the server (results are trimmed from the end, system rows last).
    static let maximumReplyBytes = 512 * 1024
    /// How long a client waits for a whole scan reply (the server's scan
    /// takes about a second: systemctl, /proc and the dashboard check).
    static let clientTimeout: TimeInterval = 6
}

/// What `GET /v1/scan` returns.
struct PeerScanResponse: Codable, Equatable {
    let schema: String
    /// `linux` or `macos`: where the scan ran.
    let platform: String
    /// ISO-8601 UTC.
    let scannedAt: String
    let results: [DiscoveredService]

    /// Fits the reply under `limit` by dropping rows from the end (the
    /// scanner orders user rows first, system rows last).
    static func fitted(platform: String, scannedAt: Date, results: [DiscoveredService],
                       limit: Int = PeerScan.maximumReplyBytes) -> PeerScanResponse {
        var kept = results
        let encoder = JSONEncoder()
        let stamp = PeerTime.string(scannedAt)
        while true {
            let response = PeerScanResponse(schema: PeerScan.schema, platform: platform, scannedAt: stamp, results: kept)
            guard !kept.isEmpty, let data = try? encoder.encode(response), data.count > limit else { return response }
            kept.removeLast(max(1, kept.count / 10))
        }
    }
}

enum PeerTime {
    static func string(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    static func date(_ text: String) -> Date? { ISO8601DateFormatter().date(from: text) }
}

/// Pairing tokens. A token is shown once, when `services-hub pair` creates it;
/// the server keeps only its SHA-256. 32 random bytes as 64 lowercase hex
/// characters, prefixed so a token is recognisable in a file: `shp_<hex>`.
enum PeerToken {
    static let prefix = "shp_"

    static func generate() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return prefix + hex(bytes)
    }

    /// `shp_` + 64 lowercase hex characters, nothing else.
    static func isWellFormed(_ token: String) -> Bool {
        guard token.hasPrefix(prefix) else { return false }
        let body = token.utf8.dropFirst(prefix.utf8.count)
        return body.count == 64 && body.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// What the server stores: the SHA-256 of the token's bytes, hex.
    static func digest(_ token: String) -> String { hex(SHA256Digest.hash(Array(token.utf8))) }

    /// Compares every position, also for different lengths, so the time taken
    /// says nothing about where two values differ.
    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let left = Array(a.utf8), right = Array(b.utf8)
        var difference = left.count ^ right.count
        for index in 0..<max(left.count, right.count) {
            difference |= Int((index < left.count ? left[index] : 0) ^ (index < right.count ? right[index] : 0))
        }
        return difference == 0
    }

    static func hex(_ bytes: [UInt8]) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Reads a token from a file or stdin text: one line, surrounding
    /// whitespace dropped; nil unless it is a well-formed token.
    static func parse(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return isWellFormed(trimmed) ? trimmed : nil
    }
}

/// SHA-256 (FIPS 180-4) in plain Swift: the Linux build has no CryptoKit and
/// the package takes no dependencies. Only used to store token digests.
enum SHA256Digest {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    static func hash(_ message: [UInt8]) -> [UInt8] {
        var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        var data = message
        let bitLength = UInt64(message.count) &* 8
        data.append(0x80)
        while data.count % 64 != 56 { data.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) { data.append(UInt8((bitLength >> UInt64(shift)) & 0xff)) }
        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        var w = [UInt32](repeating: 0, count: 64)
        for chunk in stride(from: 0, to: data.count, by: 64) {
            for i in 0..<16 {
                let b = chunk + i * 4
                w[i] = UInt32(data[b]) << 24 | UInt32(data[b + 1]) << 16 | UInt32(data[b + 2]) << 8 | UInt32(data[b + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ (~e & g)
                let t1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let t2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d
            h[4] = h[4] &+ e; h[5] = h[5] &+ f; h[6] = h[6] &+ g; h[7] = h[7] &+ hh
        }
        return h.flatMap { word in [24, 16, 8, 0].map { UInt8((word >> UInt32($0)) & 0xff) } }
    }
}

/// An IP address compared by value, not by spelling: `::1` and
/// `0:0:0:0:0:0:0:1` are one address, `::ffff:10.0.0.5` is the IPv4
/// `10.0.0.5`. Host names, wildcard words and scoped literals are not
/// addresses (nil).
struct NumericAddress: Hashable {
    let isIPv6: Bool
    let bytes: [UInt8]

    init?(_ literal: String) {
        var text = literal.lowercased()
        if text.hasPrefix("[") && text.hasSuffix("]") { text = String(text.dropFirst().dropLast()) }
        guard !text.contains("%") else { return nil }
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            isIPv6 = false
            bytes = withUnsafeBytes(of: &v4) { Array($0) }
            return
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, text, &v6) == 1 else { return nil }
        let all = withUnsafeBytes(of: &v6) { Array($0) }
        if Array(all.prefix(12)) == [UInt8](repeating: 0, count: 10) + [0xff, 0xff] {
            isIPv6 = false
            bytes = Array(all[12..<16])
        } else {
            isIPv6 = true
            bytes = all
        }
    }
}

/// Which network an IP literal belongs to (Visualizer's `DashboardNetworkScope`).
/// Only these three are ever served or paired with: a token travels over
/// plain HTTP, so public addresses and host names are refused.
enum PeerNetworkScope: String, Codable, Hashable {
    case loopback, lan, tailscale

    static func classify(_ literal: String) -> PeerNetworkScope? {
        // A scoped literal (`fe80::1%eth0`) is ambiguous without its interface.
        guard !literal.contains("%") else { return nil }
        var v4 = in_addr()
        if inet_pton(AF_INET, literal, &v4) == 1 {
            return classifyV4(withUnsafeBytes(of: &v4) { Array($0) })
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, literal, &v6) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: &v6) { Array($0) }
        if Array(bytes.prefix(12)) == [UInt8](repeating: 0, count: 10) + [0xff, 0xff] {
            return classifyV4(Array(bytes[12..<16]))
        }
        if bytes.prefix(15).allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return .loopback }
        if Array(bytes.prefix(6)) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0] { return .tailscale }
        if bytes[0] == 0xfc || bytes[0] == 0xfd { return .lan }
        return nil
    }

    private static func classifyV4(_ b: [UInt8]) -> PeerNetworkScope? {
        if b[0] == 127 { return .loopback }
        if b[0] == 100 && (b[1] & 0xc0) == 0x40 { return .tailscale }
        if b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168) { return .lan }
        return nil
    }

    /// `::ffff:192.168.1.5` → `192.168.1.5`, brackets dropped, lower case.
    static func normalized(_ host: String) -> String {
        var text = host.lowercased()
        if text.hasPrefix("[") && text.hasSuffix("]") { text = String(text.dropFirst().dropLast()) }
        var v4 = in_addr()
        if text.hasPrefix("::ffff:"), inet_pton(AF_INET, String(text.dropFirst(7)), &v4) == 1 {
            return String(text.dropFirst(7))
        }
        return text
    }
}

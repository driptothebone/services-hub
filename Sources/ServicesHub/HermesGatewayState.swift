// Hermes agent rows (#27): one row per Hermes profile, answered from the
// Hermes gateway's own state file instead of a process line.
//
// Hermes now runs ONE gateway process that serves several profiles, so no
// per-profile process line exists and the installed `pgrep` patterns
// (`--profile <name> gateway run`, `hermes_cli.main gateway run`) match
// nothing. Stock Hermes writes `<hermes home>/gateway_state.json`:
// `kind: "hermes-gateway"`, `gateway_state`, `pid`, `served_profiles` (the
// profiles that gateway serves) and `parked_profiles` (name -> reason, the
// profiles it could not serve). A profile is up while that file says a live
// gateway serves it.
//
// No process is launched for this check: the file is stat'ed once per status
// round and read again only when its identity (device, inode, mtime, size)
// changed. Anything unexpected (no file, unreadable, not JSON, not a gateway
// record, a dead pid) reads as not running, never as a crash or a guess.
// Foundation only, so the policy builds and is tested on Linux too.
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A manifest's `hermes-profile` health check: up while a live Hermes gateway
/// says in its state file that it serves `profile`.
struct HermesProfileCheck: Equatable {
    /// The profile a bare `hermes_cli.main gateway run` process served.
    static let defaultProfile = "default"
    static let stateFileName = "gateway_state.json"

    let profile: String
    /// The Hermes home as the manifest wrote it (`~` allowed); nil means
    /// `~/.hermes` (`Paths.hermesHome`).
    let hermesHome: String?

    init(profile: String, hermesHome: String? = nil) {
        self.profile = profile
        self.hermesHome = hermesHome
    }

    /// Hermes' own profile-id rule (`hermes_constants.PROFILE_ID_RE`,
    /// `^[a-z0-9][a-z0-9_-]{0,63}$`). It also keeps the name a single path
    /// component.
    static func isValidProfile(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard (1...64).contains(bytes.count) else { return false }
        func lowerOrDigit(_ byte: UInt8) -> Bool { (0x61...0x7A).contains(byte) || (0x30...0x39).contains(byte) }
        return lowerOrDigit(bytes[0]) && bytes.dropFirst().allSatisfy { lowerOrDigit($0) || $0 == 0x5F || $0 == 0x2D }
    }

    /// `~`, `~/...` or an absolute path, without control characters.
    static func isValidHome(_ raw: String) -> Bool {
        guard !raw.isEmpty, !raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return false }
        return raw == "~" || raw.hasPrefix("~/") || raw.hasPrefix("/")
    }

    /// The profile an installed legacy manifest watched (#27): a `pgrep`
    /// check with exactly one pattern, exactly `--profile <name> gateway run`
    /// or `hermes_cli.main gateway run` (the default profile). Anything else
    /// stays a pgrep check. The manifest file itself is never rewritten.
    static func legacyProfile(pgrepPatterns patterns: [String]?) -> String? {
        guard let patterns, patterns.count == 1 else { return nil }
        let pattern = patterns[0]
        if pattern == "hermes_cli.main gateway run" { return defaultProfile }
        let prefix = "--profile ", suffix = " gateway run"
        let bytes = Array(pattern.utf8)
        guard bytes.count > prefix.utf8.count + suffix.utf8.count,
              pattern.hasPrefix(prefix), pattern.hasSuffix(suffix) else { return nil }
        let name = String(decoding: bytes[prefix.utf8.count..<(bytes.count - suffix.utf8.count)], as: UTF8.self)
        return isValidProfile(name) ? name : nil
    }

    /// The profile a Hermes gateway LaunchAgent label could name (#27): Hermes
    /// labels it exactly `ai.hermes.gateway` (the default home, so the default
    /// profile) or `ai.hermes.gateway-<suffix>`. The suffix is a profile name
    /// for `<home>/profiles/<name>`, but stock Hermes (`_profile_suffix`) uses
    /// the same spelling with an 8-hex path hash for a custom `HERMES_HOME`
    /// outside `profiles/` (`ai.hermes.gateway-f16ec4c4`), and a hash is a
    /// valid profile name too. So this is only the candidate:
    /// `launchdProfile(label:home:folder:)` decides. Any other label is nil.
    static func legacyProfile(launchdLabel label: String?) -> String? {
        guard let label else { return nil }
        let bare = "ai.hermes.gateway"
        if label == bare { return defaultProfile }
        let prefix = bare + "-"
        guard label.hasPrefix(prefix) else { return nil }
        let name = String(decoding: Array(label.utf8).dropFirst(prefix.utf8.count), as: UTF8.self)
        return isValidProfile(name) ? name : nil
    }

    /// The Hermes profile a `launchd` check of a Hermes gateway job is read
    /// as (#27 fix round 2), or nil: then it stays a plain launchd check
    /// (the job is queried, Running/Off and the reason come from launchd).
    /// Precedence: the bare `ai.hermes.gateway` is the default profile;
    /// `ai.hermes.gateway-<s>` is profile `s` only when `<home>/profiles/<s>`
    /// is a folder (`folder` says `.present`). A missing folder, or one we
    /// cannot look at, keeps the launchd job: a custom-home gateway's job
    /// (path-hash suffix) has no such folder, while a profile that moved
    /// into the shared gateway keeps its folder and lost its job. A
    /// launchd row is never told "no such Hermes profile". Read-only: the
    /// folder is stat'ed, the manifest file is never rewritten.
    static func launchdProfile(label: String?, home: String,
                               folder: (String) -> HermesProfileFolder) -> String? {
        guard let label, let profile = legacyProfile(launchdLabel: label) else { return nil }
        if label == "ai.hermes.gateway" { return profile }
        return folder(profileDirectory(home: home, profile: profile)) == .present ? profile : nil
    }

    /// The Hermes home folder: `hermesHome` with `~` meaning `userHome`, or
    /// `defaultHome` when the manifest names none. nil when it is invalid.
    func homeDirectory(userHome: String, defaultHome: String) -> String? {
        guard let raw = hermesHome else { return defaultHome }
        guard Self.isValidHome(raw) else { return nil }
        if raw == "~" { return userHome }
        if raw.hasPrefix("~/") { return userHome + String(raw.dropFirst()) }
        return raw
    }

    /// The shared gateway's state file, in the Hermes home.
    static func sharedStateFile(home: String) -> String { "\(home)/\(stateFileName)" }

    /// A profile's own state file, written by a gateway that runs for that
    /// profile alone (one process per profile, the older Hermes layout).
    static func profileStateFile(home: String, profile: String) -> String {
        "\(profileDirectory(home: home, profile: profile))/\(stateFileName)"
    }

    /// A named profile's folder (`hermes profile create` makes it).
    static func profileDirectory(home: String, profile: String) -> String {
        "\(home)/profiles/\(profile)"
    }
}

/// What one stat of a profile folder says (#27). `unknown` (no permission,
/// an I/O error) is neither proof the profile exists nor that it is gone.
enum HermesProfileFolder: Equatable {
    case present
    /// Nothing there, or something that is not a folder.
    case absent
    case unknown

    /// One read-only `stat`; the only place that looks at a profile folder
    /// (`HermesGatewayRound.folder(_:)` caches it per round).
    static func at(_ path: String) -> HermesProfileFolder {
        var info = stat()
        if stat(path, &info) == 0 {
            return (UInt32(info.st_mode) & 0o170000) == 0o040000 ? .present : .absent
        }
        return (errno == ENOENT || errno == ENOTDIR) ? .absent : .unknown
    }
}

/// The fields of one `gateway_state.json` this check reads. Other fields
/// are ignored, whatever their type.
struct HermesGatewayState: Equatable {
    var kind: String?
    var gatewayState: String?
    var pid: Int?
    /// nil when the file has none (a single-profile gateway writes none or `[]`).
    var servedProfiles: [String]?
    var parkedProfiles: Set<String> = []

    /// Hermes writes well under 4 KiB; anything over this is not its file.
    static let maximumBytes = 1 << 20

    private struct Raw: Decodable {
        let kind: String?
        let gatewayState: String?
        let pid: Int?
        let servedProfiles: [String]?
        let parkedProfiles: Names?

        enum CodingKeys: String, CodingKey {
            case kind, pid
            case gatewayState = "gateway_state"
            case servedProfiles = "served_profiles"
            case parkedProfiles = "parked_profiles"
        }
    }

    /// The keys of a JSON object; its values may be anything (Hermes writes
    /// the parking reason there).
    private struct Names: Decodable {
        let keys: Set<String>
        private struct Key: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }
        init(from decoder: Decoder) throws {
            keys = Set(try decoder.container(keyedBy: Key.self).allKeys.map(\.stringValue))
        }
    }

    /// nil when the bytes are not a JSON object with these fields' types
    /// (a `pid` of `true` or `1.5` is malformed, not pid 1).
    static func parse(_ data: Data) -> HermesGatewayState? {
        guard data.count <= maximumBytes, let raw = try? JSONDecoder().decode(Raw.self, from: data) else { return nil }
        return HermesGatewayState(kind: raw.kind, gatewayState: raw.gatewayState, pid: raw.pid,
                                  servedProfiles: raw.servedProfiles, parkedProfiles: raw.parkedProfiles?.keys ?? [])
    }
}

/// What one state file said.
enum HermesGatewayReading: Equatable {
    case missing
    case unreadable
    case malformed
    case state(HermesGatewayState)
}

/// One Hermes profile's state, as a row shows it: only `running` is Running.
enum HermesProfileStatus: Equatable {
    case running
    /// The gateway runs but parked this profile (`parked_profiles`).
    case parked
    /// A live gateway runs, but not for this profile.
    case notServed
    /// As `notServed`, and `<hermes home>/profiles/<profile>` does not
    /// exist: the profile was deleted (or never made) on this machine.
    case noSuchProfile
    /// The file says the gateway is not running (stopped, starting, ...).
    case gatewayNotRunning
    /// The file says running, but its pid is not alive.
    case gatewayGone
    case stateMissing
    case stateUnreadable
    /// Not JSON, wrong field types, or not a `hermes-gateway` record.
    case stateMalformed
    /// The manifest's profile or hermes_home is not valid.
    case invalidCheck

    var isRunning: Bool { self == .running }

    /// For the diagnostics log; the card asks for "parked" as the parked reason.
    var reason: String {
        switch self {
        case .running: return "running"
        case .parked: return "parked"
        case .notServed: return "profile not served by the Hermes gateway"
        case .noSuchProfile: return "no such Hermes profile"
        case .gatewayNotRunning: return "Hermes gateway not running"
        case .gatewayGone: return "Hermes gateway process is gone"
        case .stateMissing: return "no Hermes gateway state file"
        case .stateUnreadable: return "Hermes gateway state file unreadable"
        case .stateMalformed: return "Hermes gateway state file malformed"
        case .invalidCheck: return "invalid hermes-profile check"
        }
    }

    /// One file's answer for `profile`. `owner` is the profile whose home
    /// holds the file.
    ///
    /// A standalone gateway record with no `served_profiles` or an empty list
    /// serves its owner only. Hermes' `_served_from_identity` reader in
    /// `gateway/host_attach.py` uses the same rule. For the shared file the owner is
    /// `default`; for `profiles/<p>/gateway_state.json` it is `<p>`. A stale
    /// per-profile record (`stopped`, `served_profiles: []`) still reads Off
    /// because it is not `running`.
    static func of(_ reading: HermesGatewayReading, owner: String, profile: String,
                   isAlive: (pid_t) -> Bool) -> HermesProfileStatus {
        switch reading {
        case .missing: return .stateMissing
        case .unreadable: return .stateUnreadable
        case .malformed: return .stateMalformed
        case .state(let state):
            guard state.kind == "hermes-gateway" else { return .stateMalformed }
            guard state.gatewayState == "running" else { return .gatewayNotRunning }
            guard let pid = state.pid, pid > 0, pid <= Int(Int32.max), isAlive(pid_t(pid)) else { return .gatewayGone }
            if state.parkedProfiles.contains(profile) { return .parked }
            if let served = state.servedProfiles, !served.isEmpty {
                return served.contains(profile) ? .running : .notServed
            }
            return profile == owner ? .running : .notServed
        }
    }
}

/// State files read so far, keyed by path. A file is read again only when
/// its device, inode, modification time (ns) or size changed; Hermes
/// replaces it by rename on every update, so a new inode is a new record.
/// Shared by every status round (`Services.hermesGatewayStates`).
final class HermesGatewayStateCache: @unchecked Sendable {
    struct FileIdentity: Equatable {
        let device: UInt64
        let inode: UInt64
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
        let size: Int64
    }

    private let lock = NSLock()
    private var entries: [String: (identity: FileIdentity, reading: HermesGatewayReading)] = [:]
    private var lastNote: [String: String] = [:]
    private var fileReads = 0
    private let log: ((String) -> Void)?

    /// `log` gets one line when a file's outcome changes (missing,
    /// unreadable, malformed, readable again), never one per probe.
    init(log: ((String) -> Void)? = nil) {
        self.log = log
    }

    /// Files opened and read so far (tests count reads per round).
    var reads: Int {
        lock.lock()
        defer { lock.unlock() }
        return fileReads
    }

    func reading(at path: String) -> HermesGatewayReading {
        lock.lock()
        defer { lock.unlock() }
        var info = stat()
        guard stat(path, &info) == 0 else {
            let reading: HermesGatewayReading = (errno == ENOENT || errno == ENOTDIR) ? .missing : .unreadable
            entries[path] = nil
            note(path, reading)
            return reading
        }
        if let cached = entries[path], cached.identity == Self.identity(info) { return cached.reading }
        fileReads += 1
        let (identity, reading) = Self.read(path)
        entries[path] = identity.map { ($0, reading) }
        note(path, reading)
        return reading
    }

    private func note(_ path: String, _ reading: HermesGatewayReading) {
        let outcome: String
        switch reading {
        case .missing: outcome = "missing"
        case .unreadable: outcome = "unreadable"
        case .malformed: outcome = "malformed"
        case .state: outcome = "readable"
        }
        let previous = lastNote[path]
        guard previous != outcome else { return }
        lastNote[path] = outcome
        // A file that is fine from the start is not news.
        if previous == nil && outcome == "readable" { return }
        log?("Hermes gateway state \(path): \(outcome == "readable" ? "readable again" : outcome)")
    }

    static func identity(_ info: stat) -> FileIdentity {
        #if canImport(Darwin)
        let modified = info.st_mtimespec
        #else
        let modified = info.st_mtim
        #endif
        // dev_t is signed on Darwin and unsigned on Linux: keep the bits, never trap.
        return FileIdentity(device: UInt64(truncatingIfNeeded: info.st_dev), inode: UInt64(truncatingIfNeeded: info.st_ino),
                            modifiedSeconds: Int64(modified.tv_sec), modifiedNanoseconds: Int64(modified.tv_nsec),
                            size: Int64(info.st_size))
    }

    /// One bounded read of a regular file. The identity is the opened file's
    /// own (`fstat`), so a file replaced between the round's stat and this
    /// open is cached under what was actually read.
    private static func read(_ path: String) -> (FileIdentity?, HermesGatewayReading) {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return (nil, errno == ENOENT || errno == ENOTDIR ? .missing : .unreadable) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return (nil, .unreadable) }
        let identity = identity(info)
        guard (UInt32(info.st_mode) & 0o170000) == 0o100000 else { return (identity, .unreadable) }
        guard info.st_size <= Int64(HermesGatewayState.maximumBytes),
              let data = try? handle.read(upToCount: HermesGatewayState.maximumBytes + 1) ?? Data() else {
            return (identity, .unreadable)
        }
        guard data.count <= HermesGatewayState.maximumBytes else { return (identity, .unreadable) }
        guard let state = HermesGatewayState.parse(data) else { return (identity, .malformed) }
        return (identity, .state(state))
    }
}

/// The Hermes answers of one status round: each state file is looked at
/// (stat, and a read only when it changed) at most once per round, however
/// many rows ask. A new round looks again.
final class HermesGatewayRound: @unchecked Sendable {
    private let lock = NSLock()
    private let cache: HermesGatewayStateCache
    private let isAlive: (pid_t) -> Bool
    private var readings: [String: HermesGatewayReading] = [:]
    private var folders: [String: HermesProfileFolder] = [:]

    /// `isAlive` is a test seam; production asks the kernel (`kill(pid, 0)`),
    /// which launches nothing.
    init(cache: HermesGatewayStateCache,
         isAlive: @escaping (pid_t) -> Bool = { $0 > 0 && kill($0, 0) == 0 }) {
        self.cache = cache
        self.isAlive = isAlive
    }

    func reading(at path: String) -> HermesGatewayReading {
        lock.lock()
        defer { lock.unlock() }
        if let known = readings[path] { return known }
        let fresh = cache.reading(at: path)
        readings[path] = fresh
        return fresh
    }

    /// The shared gateway (`<home>/gateway_state.json`) answers first; its
    /// per-profile `gateway_state.json` files are ignored for every profile it
    /// serves or parks. Only a profile the shared gateway does not serve is
    /// looked up in its own `<home>/profiles/<p>/gateway_state.json`, where a
    /// gateway that runs for that profile alone writes; that file counts only
    /// when it names another live gateway than the shared one.
    func status(_ check: HermesProfileCheck, userHome: String, defaultHome: String) -> HermesProfileStatus {
        guard HermesProfileCheck.isValidProfile(check.profile),
              let home = check.homeDirectory(userHome: userHome, defaultHome: defaultHome) else { return .invalidCheck }
        let sharedReading = reading(at: HermesProfileCheck.sharedStateFile(home: home))
        let shared = HermesProfileStatus.of(sharedReading, owner: HermesProfileCheck.defaultProfile,
                                            profile: check.profile, isAlive: isAlive)
        if shared == .running || shared == .parked || check.profile == HermesProfileCheck.defaultProfile { return shared }
        let ownReading = reading(at: HermesProfileCheck.profileStateFile(home: home, profile: check.profile))
        if case .state(let own) = ownReading, case .state(let gateway) = sharedReading,
           own.pid != nil, own.pid == gateway.pid {
            return shared
        }
        let own = HermesProfileStatus.of(ownReading, owner: check.profile, profile: check.profile, isAlive: isAlive)
        if own == .running || own == .parked { return own }
        // Not served, and no profile of that name on this machine (a profile
        // deleted after its row was added): say so. Still Off either way.
        if shared == .notServed, ownReading == .missing,
           folder(HermesProfileCheck.profileDirectory(home: home, profile: check.profile)) == .absent {
            return .noSuchProfile
        }
        return shared
    }

    /// What is at `path` (`HermesProfileFolder.at`), looked at once per
    /// round. Used both for the "no such Hermes profile" reason (only
    /// `.absent` counts) and for whether a Hermes launchd label is that
    /// profile (only `.present` counts, `ServiceManifest.hermesProfileCheck`).
    func folder(_ path: String) -> HermesProfileFolder {
        lock.lock()
        defer { lock.unlock() }
        if let known = folders[path] { return known }
        let fresh = HermesProfileFolder.at(path)
        folders[path] = fresh
        return fresh
    }
}

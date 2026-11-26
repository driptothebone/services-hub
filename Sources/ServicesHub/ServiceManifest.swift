import CryptoKit
import Darwin
import Foundation

/// How a service is reached: a `server` is listening on a port (we can show it),
/// a `daemon` is a background process with no port. Drives the per-row kind badge.
enum ServiceKind: Equatable {
    case server(port: Int?)
    case daemon

    /// Compact badge text — the port for servers (for example, ":8788"), else the kind word.
    var badge: String {
        switch self {
        case .server(let port?): return ":\(port)"
        case .server(nil): return "server"
        case .daemon: return "daemon"
        }
    }

    var isServer: Bool { if case .server = self { return true }; return false }
}

/// Enforces the core safety invariant: a service is an explicit executable + args[],
/// never a shell *command string*. Refuses `sh -c "…"` and its disguises (combined
/// flags like `-lc`/`-cu`, and `env … sh -c …`). A shell running a script *file*
/// (`bash deploy.sh`, no `-c`) is allowed — that's not a command string.
enum CommandSafety {
    static let shellBasenames: Set<String> =
        ["sh", "bash", "zsh", "dash", "fish", "ksh", "csh", "tcsh"]

    static func isShellCommandString(command: String, args: [String]) -> Bool {
        let expanded = (command as NSString).expandingTildeInPath
        func basename(_ path: String) -> String {
            if (path as NSString).isAbsolutePath {
                return URL(fileURLWithPath: path).resolvingSymlinksInPath().lastPathComponent
            }
            return (path as NSString).lastPathComponent
        }
        var base = basename(expanded)
        var rest = args

        // env -S interprets a command string itself. Refuse split-string and
        // unknown options instead of guessing their operand grammar. Unwrap
        // nested env invocations with a depth bound; aliases resolve as well.
        var depth = 0
        while base == "env" {
            depth += 1
            guard depth <= 8 else { return true }
            var i = 0
            while i < rest.count {
                let a = rest[i]
                if a == "--" { i += 1; break }
                if a == "-u" || a == "-P" {
                    guard i + 1 < rest.count else { return true }
                    i += 2; continue
                }
                if a == "-" || a.range(of: "^-[iv]+$", options: .regularExpression) != nil {
                    i += 1; continue
                }
                if a.hasPrefix("-") { return true }
                if a.contains("=") { i += 1; continue }
                break
            }
            guard i < rest.count else { return false }
            base = basename(rest[i])
            rest = Array(rest[(i + 1)...])
        }

        guard shellBasenames.contains(base) else { return false }
        for a in rest {
            // A shell flag cluster containing `c` is a command-string invocation:
            // -c, -lc, -cu, -xc, … (a single leading dash, then letters incl. c).
            if a.range(of: "^-[A-Za-z]*c", options: .regularExpression) != nil { return true }
            if a == "--command" || a == "-command" { return true }
        }
        return false
    }
}

/// Who owns a service's lifecycle. `supervised`: Services Hub is the owner — it
/// persists on/off intent, autostarts, and respawns per the `restart` policy.
/// `cooperative`: something else owns the process (Hermes, launchd, another app);
/// Services Hub only observes and sends one-shot start/stop requests.
enum ServiceMode: String, Codable {
    case supervised
    case cooperative
}

/// A declarative, user-droppable service definition — the unit the whole app is
/// built on (see docs/EXTENSIBILITY.md). Parsed from JSON files in the hub's
/// `services-enabled/` directory. The runtime that starts/stops/health-checks one
/// of these lives in `ServiceProcesses.swift` (`Services.*Manifest`), on a serial
/// queue with SIGTERM→waitForExit discipline.
/// Reference to a launchd-owned job. Services Hub controls it only through
/// launchd (`kickstart`/`bootstrap` to start, `bootout` to stop) and never
/// spawns or signals the process itself — so a `KeepAlive` job's stop sticks.
struct LaunchdJob: Codable, Equatable {
    /// The launchd label, e.g. `ai.hermes.gateway-demo`.
    let label: String
    /// Job plist path, needed to start (bootstrap) again after a stop (bootout).
    /// Defaults to `~/Library/LaunchAgents/<label>.plist`.
    var plist: String?
}

/// A cross-app shared switch: toggling writes a tiny JSON desired-state file
/// (`{"enabled": Bool, "updatedAt": epoch-seconds, "source": String}`) that the
/// owning app watches; liveness is observed through the normal healthcheck.
/// Services Hub owns NO process for these — the exec/signal/port-fallback stop
/// paths are structurally unreachable, so a switch manifest can never touch the
/// owner app. Cross-app controls are represented as plain `switch` manifests.
struct SwitchControl: Codable, Equatable {
    /// Path of the state file to write (`~` expanded).
    let stateFile: String
    /// Value written as `source` (defaults to "services-hub").
    var source: String?

    enum CodingKeys: String, CodingKey {
        case stateFile = "state_file"
        case source
    }
}

/// A read-only monitored item (added from a scan): Services Hub only watches
/// the healthcheck and owns NO control channel — no command, no launchd job, no
/// switch file. Start/stop are structurally unreachable, so it can never be
/// opted into control; edit it into an exec/launchd/switch item for that.
/// `process` (an executable/command name) lets a port check tell the item from
/// an unrelated program that later takes the same port.
struct ObserveOnly: Codable, Equatable {
    var process: String?
}

struct ServiceManifest: Codable, Identifiable, Equatable {
    var schemaVersion: Int = 1
    let id: String
    let name: String
    var category: String?           // optional user grouping; falls back to ServiceKind
    /// Optional exact HTTP(S) address for the row’s Open in Browser action.
    var openURL: String?
    var cwd: String?
    let command: String
    var args: [String] = []
    var env: [String: String] = [:]
    /// Env-var NAMES whose values live in the macOS Keychain, never in this file
    /// (see `ServiceSecrets`). Resolved and injected at start; a missing one faults
    /// the launch instead of running with a blank credential.
    var secretEnv: [String] = []
    /// A launchd-owned job controlled through launchd itself (kickstart/bootout),
    /// never by spawning or signaling the process directly. A KeepAlive job's stop
    /// then actually sticks instead of being respawned seconds later. Forces
    /// cooperative mode — launchd stays the owner.
    var launchd: LaunchdJob?
    /// A shared desired-state switch (write a file, observe a port, own no
    /// process). Forces cooperative mode; mutually exclusive with `launchd`.
    var switchControl: SwitchControl?
    /// Read-only monitoring (see `ObserveOnly`). Forces cooperative mode;
    /// mutually exclusive with `launchd` and `switch`.
    var observe: ObserveOnly?
    /// Lifecycle ownership. Explicit when authored by the current form; older
    /// manifests omit it and `resolvedMode` infers it from the legacy fields.
    var mode: ServiceMode?
    /// Supervised-mode lifecycle: start when Services Hub launches, and the respawn
    /// policy (`no` | `on-failure` | `always`). Ignored in cooperative mode.
    var autostart: Bool = false
    var restart: String?
    var stop: StopSpec?
    var healthcheck: HealthCheck

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case id, name, category, cwd, command, args, env, mode, autostart, restart, stop, healthcheck, launchd, observe
        case openURL = "open_url"
        case secretEnv = "secret_env"
        case switchControl = "switch"
    }

    /// Effective ownership. A launchd-backed service is ALWAYS cooperative —
    /// launchd owns the lifecycle and Services Hub only sends requests through it.
    /// Otherwise an explicit `mode` wins; legacy manifests authored under
    /// the original supervisor always carried `autostart`/`restart`, so their
    /// presence means supervised, and a bare manifest (older or externally
    /// authored) is cooperative.
    var resolvedMode: ServiceMode {
        if launchd != nil || switchControl != nil || observe != nil { return .cooperative }
        if let mode { return mode }
        return (autostart || restart != nil) ? .supervised : .cooperative
    }

    /// Programmatic initializer (the in-app form builds manifests with this; the
    /// custom `init(from:)` below suppresses the synthesized memberwise init).
    init(
        id: String,
        name: String,
        category: String? = nil,
        openURL: String? = nil,
        cwd: String? = nil,
        command: String,
        args: [String] = [],
        env: [String: String] = [:],
        secretEnv: [String] = [],
        launchd: LaunchdJob? = nil,
        switchControl: SwitchControl? = nil,
        observe: ObserveOnly? = nil,
        mode: ServiceMode? = nil,
        autostart: Bool = false,
        restart: String? = nil,
        stop: StopSpec? = nil,
        healthcheck: HealthCheck
    ) {
        self.schemaVersion = 1
        self.id = id
        self.name = name
        self.category = category
        self.openURL = openURL
        self.cwd = cwd
        self.command = command
        self.args = args
        self.env = env
        self.secretEnv = secretEnv
        self.launchd = launchd
        self.switchControl = switchControl
        self.observe = observe
        self.mode = mode
        self.autostart = autostart
        self.restart = restart
        self.stop = stop
        self.healthcheck = healthcheck
    }

    // Custom decode so optional-with-default fields don't require every key.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        category = try c.decodeIfPresent(String.self, forKey: .category)
        openURL = try c.decodeIfPresent(String.self, forKey: .openURL)
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
        launchd = try c.decodeIfPresent(LaunchdJob.self, forKey: .launchd)
        switchControl = try c.decodeIfPresent(SwitchControl.self, forKey: .switchControl)
        observe = try c.decodeIfPresent(ObserveOnly.self, forKey: .observe)
        if [launchd != nil, switchControl != nil, observe != nil].filter({ $0 }).count > 1 {
            throw DecodingError.dataCorruptedError(
                forKey: .switchControl, in: c,
                debugDescription: "a manifest can be only one of launchd-backed, a switch or observe-only"
            )
        }
        // launchd/switch/observe manifests carry no exec command — and deliberately
        // OMIT the key on disk, so older builds without that support fail to decode
        // them instead of mis-running them as exec services.
        if launchd == nil && switchControl == nil && observe == nil {
            command = try c.decode(String.self, forKey: .command)
        } else {
            command = try c.decodeIfPresent(String.self, forKey: .command) ?? ""
        }
        args = try c.decodeIfPresent([String].self, forKey: .args) ?? []
        env = try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
        secretEnv = try c.decodeIfPresent([String].self, forKey: .secretEnv) ?? []
        if let declaredMode = try c.decodeIfPresent(String.self, forKey: .mode) {
            guard let supported = ServiceMode(rawValue: declaredMode.lowercased()) else {
                throw ManifestError.invalid("unsupported mode ‘\(declaredMode)’; use supervised or cooperative")
            }
            mode = supported
        } else { mode = nil }
        autostart = try c.decodeIfPresent(Bool.self, forKey: .autostart) ?? false
        restart = try c.decodeIfPresent(String.self, forKey: .restart)
        stop = try c.decodeIfPresent(StopSpec.self, forKey: .stop)
        healthcheck = try c.decode(HealthCheck.self, forKey: .healthcheck)
        if healthcheck.type == .launchd && launchd == nil {
            throw DecodingError.dataCorruptedError(
                forKey: .healthcheck, in: c,
                debugDescription: "a launchd healthcheck needs a launchd block"
            )
        }
        if observe != nil && !command.isEmpty {
            throw DecodingError.dataCorruptedError(
                forKey: .command, in: c,
                debugDescription: "an observe-only item has no command"
            )
        }
        try validate()
    }

    /// Validate semantic policy values at decode AND before publishing authored
    /// manifests. An unknown policy must not silently select a different lifecycle.
    func validate() throws {
        guard schemaVersion == 1 else { throw ManifestError.invalid("unsupported schema_version \(schemaVersion); only 1 is supported") }
        func policy(_ field: String, _ value: String?, _ allowed: [String]) throws {
            if let value, !allowed.contains(value) {
                throw ManifestError.invalid("unsupported \(field) ‘\(value)’; use \(allowed.joined(separator: ", "))")
            }
        }
        func duration(_ field: String, _ value: Double?, allowZero: Bool = false) throws {
            if let value, !value.isFinite || (allowZero ? value < 0 : value <= 0) {
                throw ManifestError.invalid("\(field) must be a finite \(allowZero ? "nonnegative" : "positive") number")
            }
        }
        if let openURL, ServiceBrowserAddress.webURL(openURL) == nil {
            throw ManifestError.invalid("open_url must be an http(s) URL with a host")
        }
        try policy("restart", restart, ["no", "on-failure", "always"])
        try policy("stop.strategy", stop?.strategy, ["sigterm", "sigkill"])
        try policy("stop.fallback", stop?.fallback, ["port", "pgrep"])
        try duration("stop.timeout_seconds", stop?.timeoutSeconds)
        try duration("healthcheck.interval_seconds", healthcheck.intervalSeconds)
        try duration("healthcheck.timeout_seconds", healthcheck.timeoutSeconds)
        try duration("healthcheck.start_period_seconds", healthcheck.startPeriodSeconds, allowZero: true)
        // Exact matching is not implemented by pgrep -f. Keep the legacy
        // substring declaration, but explicitly reject unsupported semantics.
        try policy("healthcheck.match", healthcheck.match, ["substring"])
        if healthcheck.type == .hermesProfile {
            guard let profile = healthcheck.profile, HermesProfileCheck.isValidProfile(profile) else {
                throw ManifestError.invalid("a hermes-profile healthcheck needs a Hermes profile name (a-z, 0-9, _ and -)")
            }
            if let home = healthcheck.hermesHome, !HermesProfileCheck.isValidHome(home) {
                throw ManifestError.invalid("healthcheck.hermes_home must be an absolute path or start with ~/")
            }
        }
    }

    /// The Hermes profile this item's row stands for (#27), or nil. A
    /// `hermes-profile` check names it. An installed manifest from before
    /// Hermes ran one gateway for several profiles is read as that
    /// profile's check: `pgrep` with exactly the one pattern
    /// `--profile <name> gateway run` or `hermes_cli.main gateway run`
    /// (whatever its `require_all`), or a `launchd` check whose job label is
    /// exactly `ai.hermes.gateway` (default) or `ai.hermes.gateway-<name>`
    /// WHILE `~/.hermes/profiles/<name>` is a folder, as a scan import
    /// writes it. Precedence for that label (fix round 2): profile folder
    /// exists -> the profile; otherwise the launchd job, a plain launchd
    /// check exactly as before #27 (stock Hermes gives a custom
    /// `HERMES_HOME` outside `profiles/` the same label with a path hash,
    /// `HermesProfileCheck.launchdProfile`). The file on disk is never
    /// rewritten: it keeps its bytes, trust and fingerprint, and the editor
    /// still shows and saves its pgrep or launchd check. Start and stop
    /// still go through that file's own launchd job or command.
    ///
    /// The one place that decides: the row label (`subtitle`) asks with a
    /// fresh look at the folder, a status probe with its round's
    /// (`HermesGatewayRound.folder`).
    var hermesProfileCheck: HermesProfileCheck? { hermesProfileCheck(folder: HermesProfileFolder.at) }

    func hermesProfileCheck(folder: (String) -> HermesProfileFolder) -> HermesProfileCheck? {
        switch healthcheck.type {
        case .hermesProfile:
            return healthcheck.profile.map { HermesProfileCheck(profile: $0, hermesHome: healthcheck.hermesHome) }
        case .pgrep:
            return HermesProfileCheck.legacyProfile(pgrepPatterns: healthcheck.patterns).map { HermesProfileCheck(profile: $0) }
        case .launchd:
            return HermesProfileCheck.launchdProfile(label: launchd?.label, home: Paths.hermesHome, folder: folder)
                .map { HermesProfileCheck(profile: $0) }
        case .tcp, .http, .pidfile:
            return nil
        }
    }

    /// Clean, minimal serialization: always write id/name/command/healthcheck +
    /// schema_version; omit empty/default optionals. (Decode tolerates any subset.)
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(category, forKey: .category)
        try c.encodeIfPresent(openURL, forKey: .openURL)
        try c.encodeIfPresent(cwd, forKey: .cwd)
        try c.encodeIfPresent(launchd, forKey: .launchd)
        try c.encodeIfPresent(switchControl, forKey: .switchControl)
        try c.encodeIfPresent(observe, forKey: .observe)
        if (launchd == nil && switchControl == nil && observe == nil) || !command.isEmpty {
            try c.encode(command, forKey: .command)
        }
        if !args.isEmpty { try c.encode(args, forKey: .args) }
        if !env.isEmpty { try c.encode(env, forKey: .env) }
        if !secretEnv.isEmpty { try c.encode(secretEnv.sorted(), forKey: .secretEnv) }
        try c.encodeIfPresent(mode, forKey: .mode)
        if autostart { try c.encode(autostart, forKey: .autostart) }
        try c.encodeIfPresent(restart, forKey: .restart)
        try c.encodeIfPresent(stop, forKey: .stop)
        try c.encode(healthcheck, forKey: .healthcheck)
    }

    /// Separate from the override so the form can show its automatic address.
    var defaultBrowserURL: URL? {
        ServiceBrowserAddress.defaultURL(
            healthURL: healthcheck.type == .http ? healthcheck.url : nil,
            tcpHost: healthcheck.type == .tcp ? healthcheck.host : nil,
            tcpPorts: healthcheck.type == .tcp ? healthcheck.port.map { [$0] } ?? [] : [])
    }

    var browserURL: URL? {
        if let openURL { return ServiceBrowserAddress.webURL(openURL) }
        return defaultBrowserURL
    }

    /// Reachability classification for the kind badge — a port-bound healthcheck
    /// (tcp/http) is a server; pgrep/pidfile is a portless daemon.
    var kind: ServiceKind {
        switch healthcheck.type {
        case .tcp: return .server(port: healthcheck.port)
        case .http: return .server(port: HealthCheck.port(fromURL: healthcheck.url))
        case .pgrep, .pidfile, .launchd, .hermesProfile: return .daemon
        }
    }

    /// How Services Hub could ever act on this item: none for an observe-only
    /// item, which therefore needs no trust review and can never be opted in.
    var controlChannel: String {
        if observe != nil { return "none" }
        if launchd != nil { return "launchd" }
        if switchControl != nil { return "switch" }
        return "exec"
    }

    var hasControlChannel: Bool { observe == nil }

    /// Card grouping: the user's `category` if set, else a kind-based default — a
    /// port-listener is a "Server", anything else is a generic "Process". (A process
    /// is neither a server nor a Telegram bot; those are explicit categories.)
    var groupName: String {
        if let c = category?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty {
            return c
        }
        return kind.isServer ? "Servers" : "Processes"
    }

    /// Short human-readable summary of how liveness is checked (for the UI row).
    /// The port lives in the kind badge, so it's left out of the prose here.
    var subtitle: String {
        if let hermes = hermesProfileCheck { return "hermes · " + hermes.profile }
        switch healthcheck.type {
        case .tcp:
            return "tcp · \(healthcheck.host ?? "127.0.0.1")"
        case .http:
            return "http · \(healthcheck.url ?? "?")"
        case .pgrep:
            return "pgrep · " + (healthcheck.patterns?.joined(separator: " + ") ?? "?")
        case .pidfile:
            return "pidfile"
        case .launchd:
            return "launchd · " + (launchd?.label ?? "?")
        case .hermesProfile:
            return "hermes · ?"
        }
    }
}

struct StopSpec: Codable, Equatable {
    var strategy: String?           // sigterm | sigkill
    var timeoutSeconds: Double?
    var fallback: String?           // port | pgrep

    enum CodingKeys: String, CodingKey {
        case strategy
        case timeoutSeconds = "timeout_seconds"
        case fallback
    }

    init(strategy: String? = nil, timeoutSeconds: Double? = nil, fallback: String? = nil) {
        self.strategy = strategy
        self.timeoutSeconds = timeoutSeconds
        self.fallback = fallback
    }
}

struct HealthCheck: Codable, Equatable {
    /// `launchd`: up while launchd reports a pid for the manifest's own job
    /// (read-only `launchctl print`); needs a `launchd` block.
    /// `hermes-profile` (#27): up while the Hermes gateway's state file says
    /// a live gateway serves `profile` (`HermesProfileCheck`).
    enum Kind: String, Codable {
        case tcp, http, pgrep, pidfile, launchd
        case hermesProfile = "hermes-profile"
    }

    let type: Kind
    var host: String?
    var port: Int?
    var url: String?
    var expectStatus: Int?
    var patterns: [String]?
    var match: String?              // reserved (exact|substring); runtime uses pgrep -f only
    var requireAll: Bool?
    var path: String?               // pidfile path
    var intervalSeconds: Double?
    var timeoutSeconds: Double?
    var startPeriodSeconds: Double?
    /// `hermes-profile`: the Hermes profile name, and the Hermes home that
    /// holds `gateway_state.json` (`~` allowed; default `~/.hermes`).
    var profile: String?
    var hermesHome: String?

    init(
        type: Kind,
        host: String? = nil,
        port: Int? = nil,
        url: String? = nil,
        expectStatus: Int? = nil,
        patterns: [String]? = nil,
        match: String? = nil,
        requireAll: Bool? = nil,
        path: String? = nil,
        intervalSeconds: Double? = nil,
        timeoutSeconds: Double? = nil,
        startPeriodSeconds: Double? = nil,
        profile: String? = nil,
        hermesHome: String? = nil
    ) {
        self.type = type
        self.host = host
        self.port = port
        self.url = url
        self.expectStatus = expectStatus
        self.patterns = patterns
        self.match = match
        self.requireAll = requireAll
        self.path = path
        self.intervalSeconds = intervalSeconds
        self.timeoutSeconds = timeoutSeconds
        self.startPeriodSeconds = startPeriodSeconds
        self.profile = profile
        self.hermesHome = hermesHome
    }

    enum CodingKeys: String, CodingKey {
        case type, host, port, url
        case expectStatus = "expect_status"
        case patterns, match
        case requireAll = "require_all"
        case path
        case intervalSeconds = "interval_seconds"
        case timeoutSeconds = "timeout_seconds"
        case startPeriodSeconds = "start_period_seconds"
        case profile
        case hermesHome = "hermes_home"
    }

    /// Pull the port out of an http healthcheck URL, defaulting to the scheme's
    /// well-known port when the URL omits it.
    static func port(fromURL url: String?) -> Int? {
        guard let url, let comps = URLComponents(string: url) else { return nil }
        if let explicit = comps.port { return explicit }
        switch comps.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }
}

/// A manifest plus where it came from + a content hash (for trust-on-first-use).
struct LoadedManifest {
    let manifest: ServiceManifest
    let sourcePath: String
    let contentHash: String
    let filesystemIdentity: String
}

enum ManifestError: LocalizedError {
    case unreadable
    case invalid(String)
    case staleGeneration

    var errorDescription: String? {
        switch self {
        case .unreadable: return "Couldn't read that file."
        case .invalid(let why): return "Not a valid service manifest: \(why)"
        case .staleGeneration: return "This service changed after the editor opened. Reopen it and review the current version before saving."
        }
    }
}

/// Discovers manifests from the hub's config directory. Phase 1 scan-on-launch of
/// `services-enabled/`, plus (Phase 3) the symlink-enable helper. Live refresh is
/// driven by `ServicesAppState`'s directory watcher; trust is enforced there too.
enum ManifestStore {
    /// IDs the app reserves for itself. There are no compiled-in services anymore,
    /// so this is empty; the guard stays as a harmless no-op (and a hook for any
    /// future reserved id).
    static let reservedIDs: Set<String> = []

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Load + decode every `*.json` in `services-enabled/` (symlinks are followed).
    /// Bad files are logged and skipped, never fatal. De-duped by id; reserved ids
    /// dropped so plugins can't impersonate a built-in.
    static func loadEnabled() -> [LoadedManifest] {
        let dir = Paths.pluginsEnabled
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
        var seen = Set<String>()
        var out: [LoadedManifest] = []
        for name in entries.sorted() where name.hasSuffix(".json") {
            let path = "\(dir)/\(name)"
            guard let identityBefore = filesystemIdentity(at: path),
                  let data = PrivateFiles.boundedRead(path),
                  filesystemIdentity(at: path) == identityBefore else { continue }
            do {
                let m = try JSONDecoder().decode(ServiceManifest.self, from: data)
                if reservedIDs.contains(m.id) {
                    log("skipping \(name): id '\(m.id)' is reserved for a built-in service")
                    continue
                }
                guard seen.insert(m.id).inserted else {
                    log("skipping \(name): duplicate id '\(m.id)'")
                    continue
                }
                out.append(LoadedManifest(
                    manifest: m,
                    sourcePath: path,
                    contentHash: sha256(data),
                    filesystemIdentity: identityBefore
                ))
            } catch {
                log("manifest decode failed (\(name)): \(error)")
            }
        }
        return out
    }

    /// Symlink a manifest into `services-enabled/` (the "link your in-repo manifest"
    /// flow). Validates it parses first. The dir watcher then live-refreshes the UI.
    @discardableResult
    static func enableManifest(at sourcePath: String) throws -> String {
        // Any extension is fine — whether the content decodes as a manifest is
        // the real gate (users add .json, .service.json, or oddly named files).
        guard let data = PrivateFiles.boundedRead(sourcePath) else { throw ManifestError.unreadable }
        let m: ServiceManifest
        do {
            m = try JSONDecoder().decode(ServiceManifest.self, from: data)
        } catch {
            throw ManifestError.invalid("\(error)")
        }
        // Name the enabled symlink by the manifest's id, not the source basename, so
        // two different files both named e.g. "service.json" can't clobber each other.
        ensureScaffold()
        let dest = "\(Paths.pluginsEnabled)/\(fileStem(m.id)).json"
        try? FileManager.default.removeItem(atPath: dest)
        try FileManager.default.createSymbolicLink(atPath: dest, withDestinationPath: sourcePath)
        return m.id
    }

    /// CLI import copies exact bytes; it never replaces an existing entry or
    /// grants trust. The source may subsequently change without changing this copy.
    static func importManifest(at path: String) throws -> String {
        guard let data = PrivateFiles.boundedRead(path) else { throw ManifestError.unreadable }
        let manifest = try JSONDecoder().decode(ServiceManifest.self, from: data)
        guard !loadEnabled().contains(where: { $0.manifest.id == manifest.id }) else { throw ManifestError.staleGeneration }
        _ = try publishManifest(manifest, data: data)
        return manifest.id
    }

    /// Author a manifest from the in-app form: pretty-print it into
    /// `services-available/<id>.json` (0600), then symlink it into `enabled/`.
    /// Returns the source path + the SHA-256 of the exact bytes written, so the
    /// caller can pre-seed trust (the watcher reads back those same bytes).
    @discardableResult
    static func writeManifest(_ m: ServiceManifest) throws -> (sourcePath: String, hash: String) {
        ensureScaffold()
        let data = try encodedManifest(m)
        return try publishManifest(m, data: data)
    }

    /// Replace only the exact generation the editor opened. The captured predecessor
    /// is quarantined and revalidated before the edited manifest is published with
    /// exclusive filesystem operations; no concurrently inserted path is overwritten.
    @discardableResult
    static func replaceManifest(
        _ manifest: ServiceManifest,
        ifMatching generation: ManifestGeneration,
        phaseHook: ((ReplacePhase) -> Void)? = nil
    ) throws -> (sourcePath: String, hash: String) {
        guard matches(generation) else { throw ManifestError.staleGeneration }
        let original = URL(fileURLWithPath: generation.sourcePath)
        let enabledQuarantine = original.deletingLastPathComponent()
            .appendingPathComponent(".services-hub-replace-\(UUID().uuidString)")
        let ownedSource = ownedManifestSource(at: generation.sourcePath)
        guard renameEntry(generation.sourcePath, to: enabledQuarantine.path),
              filesystemIdentity(at: enabledQuarantine.path) == generation.filesystemIdentity,
              let quarantinedData = PrivateFiles.boundedRead(enabledQuarantine.path),
              sha256(quarantinedData) == generation.contentHash else {
            restoreQuarantine(enabledQuarantine.path, to: generation.sourcePath)
            throw ManifestError.staleGeneration
        }

        var sourceQuarantine: URL?
        if let ownedSource {
            let source = URL(fileURLWithPath: ownedSource)
            let candidate = source.deletingLastPathComponent()
                .appendingPathComponent(".services-hub-source-replace-\(UUID().uuidString)")
            let moved = renameEntry(ownedSource, to: candidate.path)
            guard moved,
                  targetIdentity(at: candidate.path) == targetIdentity(from: generation.filesystemIdentity),
                  let sourceData = PrivateFiles.boundedRead(candidate.path),
                  sha256(sourceData) == generation.contentHash else {
                if moved { restoreQuarantine(candidate.path, to: ownedSource) }
                restoreQuarantine(enabledQuarantine.path, to: generation.sourcePath)
                throw ManifestError.staleGeneration
            }
            sourceQuarantine = candidate
        }

        phaseHook?(.predecessorQuarantined)
        guard !directoryEntryExists(at: generation.sourcePath) else {
            finishQuarantinedPredecessor(enabledQuarantine, sourceQuarantine)
            throw ManifestError.staleGeneration
        }

        do {
            let data = try encodedManifest(manifest)
            let sourceFileName = "\(fileStem(manifest.id)).generation-\(UUID().uuidString).json"
            let written = try publishManifest(manifest, data: data, sourceFileName: sourceFileName) { phase in
                if phase == .sourcePublished {
                    phaseHook?(.successorSourcePublished)
                }
            }
            finishQuarantinedPredecessor(enabledQuarantine, sourceQuarantine)
            return written
        } catch {
            rollbackReplacement(
                enabledQuarantine: enabledQuarantine,
                enabledPath: generation.sourcePath,
                sourceQuarantine: sourceQuarantine,
                sourcePath: ownedSource,
                expectedTargetIdentity: targetIdentity(from: generation.filesystemIdentity)
            )
            throw error
        }
    }

    enum ReplacePhase: Equatable {
        case predecessorQuarantined
        case successorSourcePublished
    }

    private enum PublishPhase { case sourcePublished }

    private static func encodedManifest(_ manifest: ServiceManifest) throws -> Data {
        try manifest.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        return try encoder.encode(manifest)
    }

    /// Publish with exclusive filesystem primitives. Neither the available source nor
    /// enabled entry is ever replaced. If the final symlink loses a race, the source is
    /// deliberately left as an inert available manifest rather than risking deletion
    /// of a concurrently replaced public path.
    private static func publishManifest(
        _ manifest: ServiceManifest,
        data: Data,
        sourceFileName: String? = nil,
        phaseHook: ((PublishPhase) -> Void)? = nil
    ) throws -> (sourcePath: String, hash: String) {
        ensureScaffold()
        let fileName = "\(fileStem(manifest.id)).json"
        let source = "\(Paths.pluginsAvailable)/\(sourceFileName ?? fileName)"
        let enabled = "\(Paths.pluginsEnabled)/\(fileName)"
        let temporary = "\(Paths.pluginsAvailable)/.services-hub-write-\(UUID().uuidString)"
        let fm = FileManager.default
        guard fm.createFile(
            atPath: temporary,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw ManifestError.invalid("couldn't create a private manifest staging file")
        }
        defer { try? fm.removeItem(atPath: temporary) }
        guard renameEntryExclusively(temporary, to: source) else {
            throw ManifestError.invalid("a manifest already occupies \(fileName)")
        }
        phaseHook?(.sourcePublished)
        guard source.withCString({ target in
            enabled.withCString { link in symlink(target, link) == 0 }
        }) else {
            // Keep the unique source as an inert available manifest. Removing it by
            // path after another writer won `enabled` would reopen a TOCTOU deletion.
            throw ManifestError.invalid("an enabled service already occupies \(fileName)")
        }
        return (enabled, sha256(data))
    }

    private static func renameEntry(_ source: String, to destination: String) -> Bool {
        source.withCString { from in
            destination.withCString { to in rename(from, to) == 0 }
        }
    }

    private static func renameEntryExclusively(_ source: String, to destination: String) -> Bool {
        source.withCString { from in
            destination.withCString { to in renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 }
        }
    }

    private static func finishQuarantinedPredecessor(_ enabled: URL, _ source: URL?) {
        try? FileManager.default.removeItem(at: enabled)
        if let source { try? FileManager.default.removeItem(at: source) }
    }


    private static func rollbackReplacement(
        enabledQuarantine: URL,
        enabledPath: String,
        sourceQuarantine: URL?,
        sourcePath: String?,
        expectedTargetIdentity: String?
    ) {
        if let sourceQuarantine, let sourcePath {
            restoreQuarantine(sourceQuarantine.path, to: sourcePath)
        }
        guard !directoryEntryExists(at: enabledPath),
              sourcePath == nil || targetIdentity(at: sourcePath!) == expectedTargetIdentity
        else {
            finishQuarantinedPredecessor(enabledQuarantine, sourceQuarantine)
            return
        }
        restoreQuarantine(enabledQuarantine.path, to: enabledPath)
        if directoryEntryExists(at: enabledQuarantine.path) {
            finishQuarantinedPredecessor(enabledQuarantine, sourceQuarantine)
        }
    }

    /// Remove a service's exact filesystem generation. ID-keyed trust, secrets, and
    /// runtime records are deliberately preserved because an external writer may
    /// install a same-ID successor at any point and those records lack generation keys.
    /// Delete only when the enabled path still contains the exact bytes captured by
    /// the caller. Edits and same-id remove/re-add operations create a successor
    /// generation that a stale Stop & Remove completion must never erase.
    @discardableResult
    static func deleteManifest(
        ifMatching generation: ManifestGeneration,
        phaseHook: ((DeletePhase) -> Void)? = nil
    ) -> Bool {
        let fm = FileManager.default
        guard filesystemIdentity(at: generation.sourcePath) == generation.filesystemIdentity,
              let data = PrivateFiles.boundedRead(generation.sourcePath),
              sha256(data) == generation.contentHash,
              let manifest = try? JSONDecoder().decode(ServiceManifest.self, from: data),
              manifest.id == generation.id else { return false }

        let original = URL(fileURLWithPath: generation.sourcePath)
        let quarantine = original.deletingLastPathComponent()
            .appendingPathComponent(".services-hub-delete-\(UUID().uuidString)")
        let ownedSource = ownedManifestSource(at: generation.sourcePath)
        guard generation.sourcePath.withCString({ source in
            quarantine.path.withCString { destination in rename(source, destination) == 0 }
        }) else { return false }
        phaseHook?(.enabledEntryQuarantined)

        guard filesystemIdentity(at: quarantine.path) == generation.filesystemIdentity,
              let quarantinedData = PrivateFiles.boundedRead(quarantine.path),
              sha256(quarantinedData) == generation.contentHash else {
            restoreQuarantine(quarantine.path, to: generation.sourcePath)
            return false
        }

        var sourceQuarantine: URL?
        if let ownedSource {
            let source = URL(fileURLWithPath: ownedSource)
            let candidate = source.deletingLastPathComponent()
                .appendingPathComponent(".services-hub-source-delete-\(UUID().uuidString)")
            let moved = ownedSource.withCString { from in
                candidate.path.withCString { to in rename(from, to) == 0 }
            }
            guard moved,
                  targetIdentity(at: candidate.path) == targetIdentity(from: generation.filesystemIdentity),
                  let sourceData = PrivateFiles.boundedRead(candidate.path),
                  sha256(sourceData) == generation.contentHash else {
                if moved { restoreQuarantine(candidate.path, to: ownedSource) }
                restoreQuarantine(quarantine.path, to: generation.sourcePath)
                return false
            }
            sourceQuarantine = candidate
        }

        // These are quarantined names bound to the verified predecessor objects.
        // A successor installed at either public path is never addressed by cleanup.
        try? fm.removeItem(atPath: quarantine.path)
        if let sourceQuarantine { try? fm.removeItem(at: sourceQuarantine) }
        return true
    }

    enum DeletePhase: Equatable { case enabledEntryQuarantined }

    static func matches(_ generation: ManifestGeneration) -> Bool {
        guard filesystemIdentity(at: generation.sourcePath) == generation.filesystemIdentity,
              let data = PrivateFiles.boundedRead(generation.sourcePath),
              sha256(data) == generation.contentHash,
              let manifest = try? JSONDecoder().decode(ServiceManifest.self, from: data)
        else { return false }
        return manifest.id == generation.id
    }

    private static func generation(at path: String, requiringID id: String) -> ManifestGeneration? {
        guard let identity = filesystemIdentity(at: path),
              let data = PrivateFiles.boundedRead(path),
              let manifest = try? JSONDecoder().decode(ServiceManifest.self, from: data),
              manifest.id == id else { return nil }
        return ManifestGeneration(
            id: id,
            sourcePath: path,
            contentHash: sha256(data),
            filesystemIdentity: identity
        )
    }


    private static func ownedManifestSource(at enabledPath: String) -> String? {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: enabledPath) else { return nil }
        let raw = (target as NSString).isAbsolutePath
            ? target
            : ((enabledPath as NSString).deletingLastPathComponent as NSString).appendingPathComponent(target)
        let resolved = URL(fileURLWithPath: raw).resolvingSymlinksInPath().standardizedFileURL.path
        let available = URL(fileURLWithPath: Paths.pluginsAvailable).resolvingSymlinksInPath().standardizedFileURL.path
        guard resolved.hasPrefix(available + "/") else { return nil }
        return resolved
    }

    private static func targetIdentity(from filesystemIdentity: String) -> String? {
        let parts = filesystemIdentity.split(separator: ":")
        guard parts.count == 4 else { return nil }
        return "\(parts[2]):\(parts[3])"
    }

    private static func targetIdentity(at path: String) -> String? {
        var target = stat()
        guard path.withCString({ pointer in fstatat(AT_FDCWD, pointer, &target, 0) == 0 }) else { return nil }
        return "\(UInt64(target.st_dev)):\(UInt64(target.st_ino))"
    }

    private static func directoryEntryExists(at path: String) -> Bool {
        var entry = stat()
        return path.withCString { fstatat(AT_FDCWD, $0, &entry, AT_SYMLINK_NOFOLLOW) == 0 }
    }

    private static func restoreQuarantine(_ quarantine: String, to publicPath: String) {
        _ = renameEntryExclusively(quarantine, to: publicPath)
    }

    /// Device/inode identity of the enabled directory entry plus its resolved target.
    /// `lstat` distinguishes a removed/re-created symlink even when it points to the
    /// same unchanged bytes; `stat` distinguishes replacement of the target itself.
    static func filesystemIdentity(at path: String) -> String? {
        var entry = stat()
        var target = stat()
        let ok = path.withCString { pointer in
            fstatat(AT_FDCWD, pointer, &entry, AT_SYMLINK_NOFOLLOW) == 0
                && fstatat(AT_FDCWD, pointer, &target, 0) == 0
        }
        guard ok else { return nil }
        return "\(UInt64(entry.st_dev)):\(UInt64(entry.st_ino)):\(UInt64(target.st_dev)):\(UInt64(target.st_ino))"
    }

    /// Filesystem-safe stem for an id: a readable sanitized prefix plus a
    /// short hash of the full id, separating common sanitized-prefix collisions.
    /// Used for manifest filenames and files in the private runtime directory.
    /// This truncated digest is not a cryptographic identity or authority token.
    static func fileStem(_ id: String) -> String {
        let cleaned = String(id.map { ($0.isLetter || $0.isNumber) ? $0 : "-" })
        let h = SHA256.hash(data: Data(id.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        return "\(cleaned)-\(h)"
    }

    /// Create the config dirs (0700) and, on first run, drop a README + a disabled
    /// example so the format is discoverable. Never overwrites existing files.
    static func ensureScaffold() {
        let fm = FileManager.default
        for dir in [Paths.pluginsRoot, Paths.pluginsAvailable, Paths.pluginsEnabled] {
            if !fm.fileExists(atPath: dir) {
                try? fm.createDirectory(
                    atPath: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
        }
        let example = "\(Paths.pluginsAvailable)/example.service.json"
        if !fm.fileExists(atPath: example) {
            try? Self.exampleManifest.write(toFile: example, atomically: true, encoding: .utf8)
        }
        let readme = "\(Paths.pluginsRoot)/README.md"
        if !fm.fileExists(atPath: readme) {
            try? Self.readme.write(toFile: readme, atomically: true, encoding: .utf8)
        }
    }

    private static func log(_ message: String) {
        Diagnostics.log("ManifestStore: \(message)", to: Paths.servicesLog)
    }

    private static let exampleManifest = """
    {
      "schema_version": 1,
      "id": "com.example.my-service",
      "name": "My Service",
      "cwd": "~/path/to/project",
      "command": "~/path/to/project/.venv/bin/python3",
      "args": ["server.py"],
      "env": { "LANG": "en_US.UTF-8" },
      "mode": "supervised",
      "restart": "on-failure",
      "stop": { "strategy": "sigterm", "timeout_seconds": 10, "fallback": "port" },
      "healthcheck": {
        "type": "tcp", "host": "127.0.0.1", "port": 8000,
        "interval_seconds": 5, "timeout_seconds": 2, "start_period_seconds": 15
      }
    }
    """

    private static let readme = """
    # Services Hub — your own services

    The easiest way to add a service is the in-app form: open Services Hub from the
    menu bar and click **Add Service** (pick a template, fill in the path + how to
    health-check it, Save). That writes a manifest here for you.

    Power users can also drop a `*.json` manifest into `services-enabled/` (or
    symlink one from your project) and Services Hub will show a toggle for it.

    - `services-available/` — a place to keep manifests (see `example.service.json`).
    - `services-enabled/`   — manifests HERE are loaded and get a toggle. Symlink or
      copy a file in to enable it; remove it to make the hub forget the service.

    A manifest never auto-runs just by being discovered — it must be trusted first.
    `mode` picks who owns the lifecycle: `supervised` means Services Hub keeps the
    service in the state you set (persistent on/off intent, optional `autostart`,
    respawn per `restart`: no | on-failure | always); `cooperative` means another
    owner (an agent, launchd, an app) manages it and the row only shows observed
    reality — flipping it sends one start or stop request, never a policy. When
    `mode` is omitted, manifests with `autostart`/`restart` are supervised, bare
    ones cooperative. `command` is an explicit executable path + `args` array;
    shell strings are intentionally not supported.

    Health check `type` is one of: `tcp` (host+port), `http` (url + expect_status),
    `pgrep` (patterns[] + require_all), `pidfile` (path). See docs/EXTENSIBILITY.md
    in the Services Hub repo for the full schema and roadmap.
    """
}

// Generic process management for user-defined, manifest-driven services. All
// built-in managed services were removed as the app became a general product; the
// manifest runtime —
// `Services.{start,stop,isManifestRunning,manifestFault}` plus its private
// primitives — is now the entire engine. A `ServiceManifest` (see that file)
// describes one service; this drives it with a serial-queue + SIGTERM→waitForExit
// discipline. `command` is always an explicit executable path + args[], never a
// shell string — that is the core safety property.
import Foundation
import Network
import Security
import Darwin

/// Secret env-var values kept in the macOS login Keychain instead of in the manifest
/// file. A `ServiceManifest` stores only the env-var NAME (`secretEnv`); the value
/// lives here, keyed by service id + name.
///
/// Deliberately uses the **file-based login keychain** (NOT the data-protection
/// keychain — `kSecUseDataProtectionKeychain` is left unset), so a non-sandboxed,
/// self-signed app reaches it with **no entitlements**. Adding an entitlement would
/// change the app's Designated Requirement and break TCC grants (see AGENTS.md
/// signing guidance); this path keeps the DR byte-identical.
protocol ServiceKeychain {
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus
    func add(_ query: [String: Any]) -> OSStatus
    func copy(_ query: [String: Any]) -> (OSStatus, CFTypeRef?)
    func delete(_ query: [String: Any]) -> OSStatus
}

struct LoginServiceKeychain: ServiceKeychain {
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }
    func add(_ query: [String: Any]) -> OSStatus { SecItemAdd(query as CFDictionary, nil) }
    func copy(_ query: [String: Any]) -> (OSStatus, CFTypeRef?) {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result)
    }
    func delete(_ query: [String: Any]) -> OSStatus { SecItemDelete(query as CFDictionary) }
}

enum ServiceSecrets {
    // Compatibility namespace retained so existing user secrets remain available.
    // New public bundle identifiers do not change this persisted Keychain service.
    private static let service = "com.local.servicesapp.secrets"
    private static let separator = "::"   // ids are [A-Za-z0-9._-]+, so "::" never collides

    private static func account(_ id: String, _ name: String) -> String {
        "\(id)\(separator)\(name)"
    }

    private static func idQuery(_ id: String, _ name: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(id, name),
        ]
    }

    /// Store or replace a secret value. Returns false on a Keychain error.
    @discardableResult
    static func set(id: String, name: String, value: String, keychain: ServiceKeychain = LoginServiceKeychain()) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        let status = keychain.update(idQuery(id, name), attributes: [kSecValueData as String: data])
        if status == errSecSuccess { return true }
        // Access/permission errors must preserve the previous value. Only an
        // absent item is eligible for Add; never delete to implement replacement.
        guard status == errSecItemNotFound else { return false }
        var add = idQuery(id, name)
        add[kSecValueData as String] = data
        return keychain.add(add) == errSecSuccess
    }

    /// Read a secret value, or nil if it isn't present.
    static func get(id: String, name: String, keychain: ServiceKeychain = LoginServiceKeychain()) -> String? {
        var q = idQuery(id, name)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, out) = keychain.copy(q)
        guard status == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(id: String, name: String, keychain: ServiceKeychain = LoginServiceKeychain()) {
        _ = keychain.delete(idQuery(id, name))
    }

    /// Every account string belonging to a service id (prefix match on "<id>::").
    private static func accounts(withPrefix prefix: String, keychain: ServiceKeychain = LoginServiceKeychain()) -> [String] {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        let (status, out) = keychain.copy(q)
        guard status == errSecSuccess, let items = out as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }
            .filter { $0.hasPrefix(prefix) }
    }

    /// Remove every secret owned by a service (used when the service is deleted).
    static func deleteAll(id: String) {
        for acct in accounts(withPrefix: "\(id)\(separator)") {
            SecItemDelete([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: acct,
            ] as CFDictionary)
        }
    }

    /// Move all secrets from one service id to another (id rename during an edit) so
    /// the values survive without ever being read back into the form.
    static func migrate(from oldID: String, to newID: String, keychain: ServiceKeychain = LoginServiceKeychain()) {
        guard oldID != newID else { return }
        let prefix = "\(oldID)\(separator)"
        for acct in accounts(withPrefix: prefix, keychain: keychain) {
            let name = String(acct.dropFirst(prefix.count))
            if let value = get(id: oldID, name: name, keychain: keychain) {
                if set(id: newID, name: name, value: value, keychain: keychain) {
                    delete(id: oldID, name: name, keychain: keychain)
                }
            }
        }
    }
}

/// Services Hub drains only its supervised children's output through this
/// writer. Children never inherit the log fd, so renaming actually redirects
/// subsequent bytes rather than leaving a child writing an unlimited archive.
final class RotatingServiceLog: @unchecked Sendable {
    static let maximumBytes = 10 * 1_024 * 1_024
    // A dead child's pipe may still drain when its successor starts. Serialize
    // disk accounting across writers, not merely callbacks on one pipe.
    private static let diskLock = NSLock()
    private let path: String
    private let limit: Int
    private let lock = NSLock()
    private var handle: FileHandle?
    private var size: Int

    init?(path: String, limit: Int = maximumBytes) {
        Self.diskLock.lock(); defer { Self.diskLock.unlock() }
        guard limit > 0, let handle = PrivateFiles.openLog(path) else { return nil }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { try? handle.close(); return nil }
        // Repair an oversized legacy log without reading it into memory.
        if info.st_size > limit, ftruncate(handle.fileDescriptor, off_t(limit)) != 0 {
            try? handle.close(); return nil
        }
        self.path = path
        self.limit = limit
        self.handle = handle
        self.size = min(Int(info.st_size), limit)
    }

    @discardableResult
    func append(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        Self.diskLock.lock(); defer { Self.diskLock.unlock() }
        guard let held = handle else { return false }
        var info = stat(), entry = stat()
        if fstat(held.fileDescriptor, &info) != 0 || lstat(path, &entry) != 0
            || info.st_dev != entry.st_dev || info.st_ino != entry.st_ino {
            // Another drain rotated our descriptor into .1. Reopen the current
            // private log instead of appending to (and growing) the archive.
            try? held.close()
            handle = PrivateFiles.openLog(path)
        }
        guard let current = handle, fstat(current.fileDescriptor, &info) == 0 else { return false }
        if info.st_size > limit, ftruncate(current.fileDescriptor, off_t(limit)) != 0 { return false }
        size = min(Int(info.st_size), limit)
        var offset = 0
        do {
            while offset < data.count {
                guard let current = handle else { return false }
                if size == limit {
                    guard PrivateFiles.rotateLog(path, matching: current.fileDescriptor) else { return false }
                    try current.close()
                    handle = PrivateFiles.openLog(path)
                    size = 0
                    continue
                }
                let count = min(limit - size, data.count - offset)
                try current.write(contentsOf: data.subdata(in: offset..<(offset + count)))
                offset += count
                size += count
            }
            return true
        } catch { return false }
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        try? handle?.close()
        handle = nil
    }
    deinit { try? handle?.close() }
}

enum Services {
    private static let networkCheckQueue = DispatchQueue(label: "ServicesHub.networkCheck")

    /// First outcome wins: nil means the probe succeeded.
    private final class ProbeResult: @unchecked Sendable {
        private let lock = NSLock()
        private var failure: HealthProbeFailure?
        private var completed = false

        func complete(_ failure: HealthProbeFailure?) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !completed else { return false }
            completed = true
            self.failure = failure
            return true
        }

        /// A probe that never completed counts as a timeout, never a success.
        func read(timeout: TimeInterval) -> HealthProbeFailure? {
            lock.lock()
            defer { lock.unlock() }
            return completed ? failure : .timedOut(seconds: timeout)
        }
    }

    /// Where Services' own diagnostics are written. Set once at launch.
    static var logPath = Paths.diagnosticLog

    /// Hermes gateway state files (#27), shared by every status round: each
    /// is read again only when it changed. A file going missing, unreadable
    /// or malformed (and back) is one diagnostics line, not one per probe.
    static let hermesGatewayStates = HermesGatewayStateCache(log: { Services.appendDiagnostic($0) })

    struct ProcessIdentity: Hashable, Codable {
        let pid: pid_t
        let executablePath: String
        let startSeconds: UInt64
        let startMicroseconds: UInt64
    }

    private static func appendDiagnostic(_ message: String) {
        Diagnostics.log(message, to: logPath)
    }

    /// A health-probe hold, drop or recovery line (`HealthProbeHold.diagnostic`).
    static func logHealthProbe(_ message: String) {
        appendDiagnostic(message)
    }

    private static func appendLog(_ message: String, to path: String) {
        Diagnostics.log(message, to: path)
    }

    private static func logLaunchFailure(_ service: String, _ message: String, logPath: String, pidPath: String) {
        let line = "\(service): \(message)"
        appendLog(line, to: logPath)
        appendDiagnostic(line)
        try? FileManager.default.removeItem(atPath: pidPath)
        recordFault(message, pidPath: pidPath)
    }

    // MARK: - Fault markers (surfaced in the popover)
    //
    // A launch failure writes its reason to "<pidPath>.fault"; a successful start
    // (or an intentional stop) clears it. Status polling reads these so the UI can
    // show a red dot + tooltip explaining why a requested launch failed.

    private static func faultPath(_ pidPath: String) -> String { pidPath + ".fault" }

    private static func recordFault(_ message: String, pidPath: String) {
        try? PrivateFiles.atomicWrite(Data(message.utf8), to: faultPath(pidPath))
    }

    private static func clearFault(pidPath: String) {
        try? FileManager.default.removeItem(atPath: faultPath(pidPath))
    }

    private static func readFault(pidPath: String) -> String? {
        guard let data = PrivateFiles.boundedRead(faultPath(pidPath), maxBytes: 16_384, followSymlinks: false),
              let s = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Manifest-driven services
    //
    // Generic start/stop/health for a user-supplied ServiceManifest. The caller
    // serializes start/stop on a single queue (as ServicesAppState does). Runtime
    // pid/log/fault files are derived from the id.

    private static func manifestPidPath(_ m: ServiceManifest) -> String {
        "\(Paths.runtimeDirectory)/serviceshub-\(ManifestStore.fileStem(m.id)).pid"
    }
    private static func manifestLogPath(_ m: ServiceManifest) -> String {
        "\(Paths.runtimeDirectory)/serviceshub-\(ManifestStore.fileStem(m.id)).log"
    }

    static func manifestFault(_ m: ServiceManifest) -> String? {
        readFault(pidPath: manifestPidPath(m))
    }

    /// The captured stdout/stderr log for a manifest service (for "View Log").
    static func logFilePath(for m: ServiceManifest) -> String {
        manifestLogPath(m)
    }

    // MARK: - launchd-backed services
    //
    // A `launchd` manifest is controlled through launchd itself: start =
    // `kickstart` (loaded) or `bootstrap <plist>` (after a bootout), stop =
    // `bootout`. Never spawn or signal the process directly — that's how a
    // KeepAlive job's stop actually sticks. Always cooperative (one-shot
    // requests, observed status via the manifest healthcheck).

    private static func launchdDomain() -> String { "gui/\(getuid())" }
    private static func launchdTarget(_ label: String) -> String { "gui/\(getuid())/\(label)" }

    /// Labels Services Hub will operate on. Never system/Apple jobs; the trusted
    /// manifest names exactly one user job and that's the only thing we touch.
    static func launchdLabelAllowed(_ label: String) -> Bool {
        !label.isEmpty && !label.contains("/") && !label.hasPrefix("com.apple.")
            && !label.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    /// Runs launchctl to completion (bounded) and returns its exit status.
    /// Output is discarded — callers only branch on status.
    private static func runLaunchctl(_ args: [String], timeout: TimeInterval = 10) -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return -1 }
        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning && Date() < deadline { usleep(50_000) }
        if proc.isRunning { proc.terminate(); return -1 }
        return proc.terminationStatus
    }

    /// The running pid launchd reports for a user job, or nil (not loaded / not
    /// running / label refused). Read-only: `launchctl print` changes nothing.
    static func launchdJobPID(_ label: String) -> pid_t? {
        guard launchdLabelAllowed(label),
              let data = boundedHelperOutput(executable: URL(fileURLWithPath: "/bin/launchctl"),
                                             arguments: ["print", launchdTarget(label)], timeout: 1.0),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return parseLaunchctlPID(text)
    }

    /// The job's own `pid = N` line (top level, one tab), never a nested one.
    static func parseLaunchctlPID(_ text: String) -> pid_t? {
        for line in text.split(whereSeparator: \.isNewline) {
            guard line.hasPrefix("\tpid = ") else { continue }
            if let pid = pid_t(line.dropFirst("\tpid = ".count).trimmingCharacters(in: .whitespaces)), pid > 1 { return pid }
        }
        return nil
    }

    /// True when there is at least one listener and every one is `job` or a
    /// descendant of it (bounded walk up the parent chain).
    static func listenersBelong(_ listeners: [pid_t], toJob job: pid_t, parent: (pid_t) -> pid_t?) -> Bool {
        guard job > 1, !listeners.isEmpty else { return false }
        return listeners.allSatisfy { pid in
            var current: pid_t? = pid
            for _ in 0..<32 {
                guard let c = current, c > 1 else { return false }
                if c == job { return true }
                current = parent(c)
            }
            return false
        }
    }

    static func parentPID(_ pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }

    private static func isLaunchdJobLoaded(_ label: String) -> Bool {
        runLaunchctl(["print", launchdTarget(label)]) == 0
    }

    static func launchdPlistMatches(_ path: String, label: String) -> Bool {
        guard let data = PrivateFiles.boundedRead(path),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return false }
        return plist["Label"] as? String == label
    }

    private static func startLaunchdJob(_ job: LaunchdJob, manifest m: ServiceManifest) {
        let pidPath = manifestPidPath(m)
        let logPath = manifestLogPath(m)
        guard launchdLabelAllowed(job.label) else {
            logLaunchFailure(m.name, "refused launchd label ‘\(job.label)’ (system labels are off-limits)", logPath: logPath, pidPath: pidPath)
            return
        }
        // Health cannot establish this job's identity or suppress a request.
        let status: Int32
        if isLaunchdJobLoaded(job.label) {
            status = runLaunchctl(["kickstart", launchdTarget(job.label)])
        } else {
            let plist = expandTilde(job.plist ?? "~/Library/LaunchAgents/\(job.label).plist")
            guard FileManager.default.fileExists(atPath: plist) else {
                logLaunchFailure(m.name, "launchd job plist not found: \(plist)", logPath: logPath, pidPath: pidPath)
                return
            }
            guard launchdPlistMatches(plist, label: job.label) else {
                recordFault("LaunchAgent plist label does not match this item's native owner.", pidPath: pidPath)
                return
            }
            status = runLaunchctl(["bootstrap", launchdDomain(), plist])
        }
        if status == 0 {
            clearFault(pidPath: pidPath)
        } else {
            logLaunchFailure(m.name, "launchctl start failed (status \(status)) for \(job.label)", logPath: logPath, pidPath: pidPath)
        }
    }

    private static func stopLaunchdJob(_ job: LaunchdJob, manifest m: ServiceManifest) {
        let pidPath = manifestPidPath(m)
        let logPath = manifestLogPath(m)
        guard launchdLabelAllowed(job.label) else {
            logLaunchFailure(m.name, "refused launchd label ‘\(job.label)’ (system labels are off-limits)", logPath: logPath, pidPath: pidPath)
            return
        }
        let status = runLaunchctl(["bootout", launchdTarget(job.label)])
        // bootout is also "success" when the job wasn't loaded to begin with.
        if status == 0 || !isLaunchdJobLoaded(job.label) {
            clearFault(pidPath: pidPath)
        } else {
            logLaunchFailure(m.name, "launchctl bootout failed (status \(status)) for \(job.label)", logPath: logPath, pidPath: pidPath)
            return
        }
        // Keep the stop-then-start contract: wait (bounded) for the process to
        // actually exit so a follow-up start can't adopt a dying instance.
        let deadline = Date().addingTimeInterval(8)
        while isManifestRunning(m) && Date() < deadline { usleep(200_000) }
    }

    struct Observation {
        let running: Bool
        let portInUseByOther: Bool
        var healthFault: String? = nil
        /// Why the health probe failed, for every check type (nil when it
        /// passed): a tcp/http timeout or refusal, a local check that found
        /// no matching process or job, or a Hermes profile's reason. It
        /// only names the miss in diagnostics; holding a row depends on
        /// `listener`, never on this.
        var probeFailure: HealthProbeFailure? = nil
        /// What the listener table said; drives `HealthProbeHold`.
        var listener: ListenerEvidence = .notApplicable
    }

    /// A startup grace applies only to a child we actually own. It never makes
    /// a failed probe report running, adopts a listener, or starts/stops anything.
    /// Kernel launch time resets the grace for each real child, not each poll.
    static func healthFailure(_ manifest: ServiceManifest, healthy: Bool,
                              owned: ProcessIdentity?, now: Date = Date()) -> Bool {
        guard !healthy, manifest.resolvedMode == .supervised, let owned else { return false }
        let period = manifest.healthcheck.startPeriodSeconds ?? 0
        let startedAt = Date(timeIntervalSince1970: Double(owned.startSeconds) + Double(owned.startMicroseconds) / 1_000_000)
        let elapsed = now.timeIntervalSince(startedAt)
        return !(period.isFinite && period > 0 && elapsed >= 0 && elapsed < period)
    }

    /// Health alone is not identity: only our recorded child owning the local
    /// listening socket can be reported as running for a network endpoint.
    /// `processes` is the status refresh's round (#20): its pgrep checks
    /// answer from one own-user process snapshot where they can. Every other
    /// caller passes none and launches pgrep per pattern, as before.
    static func observation(_ m: ServiceManifest, now: Date = Date(),
                            processes: ProcessSnapshotRound? = nil) -> Observation {
        let probe = healthProbe(m, processes: processes)
        let healthy = probe == nil
        let owned = ownedIdentity(m)
        let healthFault = healthFailure(m, healthy: healthy, owned: owned, now: now)
            ? "Health check failed after startup grace period." : nil
        if m.healthcheck.type == .tcp || m.healthcheck.type == .http {
            let port = m.healthcheck.type == .tcp ? m.healthcheck.port : HealthCheck.port(fromURL: m.healthcheck.url)
            let host = m.healthcheck.type == .tcp ? (m.healthcheck.host ?? "127.0.0.1") : URL(string: m.healthcheck.url ?? "")?.host
            let local = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host?.lowercased() ?? "")
            // nil = the lookup itself failed (lsof timed out): unknown, not "no listener".
            let lookup: [pid_t]?
            if local, let port { lookup = pidsOnPort(port) } else { lookup = [] }
            let listeners = lookup ?? []
            // Multiple owners on different bind addresses make a port-only sample
            // ambiguous. Fail closed instead of attributing another listener's 200.
            // A launchd-owned item's listeners are ours to REPORT (never to signal)
            // when every listener is the job's own process or one of its children,
            // as launchd itself states the job's pid (read-only `launchctl print`).
            let ownedListener = owned.map { Set(listeners) == Set([$0.pid]) && isCurrentProcess($0) } ?? false
            // `launchctl print` only when its answer can matter: with no
            // listener (or an owned one) the job's pid changes nothing.
            let launchdListener = !listeners.isEmpty && !ownedListener
                && (m.launchd.flatMap { launchdJobPID($0.label) }.map {
                    listenersBelong(listeners, toJob: $0, parent: parentPID) } ?? false)
            // A shared-switch item names no process: its owner app reacts to
            // the state file. A healthy local listener is reported as the
            // item (status only); control still goes through the file and
            // never signals a process, so health grants no stop authority.
            let switchListener = m.switchControl != nil && local && !listeners.isEmpty
            // An observe-only item is status only: any listener counts unless
            // it names its process and a different program holds the port.
            let observedListener = m.observe != nil && local && !listeners.isEmpty
                && listeners.allSatisfy { observedProcessMatches($0, m.observe?.process) }
            let ours = ownedListener || launchdListener || (healthy && (switchListener || observedListener))
            let attributed = ownedListener || launchdListener || switchListener || observedListener
            let evidence: ListenerEvidence = !local ? .notApplicable
                : lookup == nil ? .lookupFailed
                : listeners.isEmpty ? .none
                : attributed ? .attributed : .other
            return Observation(running: healthy && ours, portInUseByOther: !ours && (healthy || !listeners.isEmpty),
                               healthFault: healthFault, probeFailure: probe, listener: evidence)
        }
        // A local check's reason (pgrep, pid file, launchd, a Hermes
        // profile's "parked" or "not served") reaches the diagnostics line.
        // With no listener evidence `HealthProbeHold` never holds on it.
        return Observation(running: healthy, portInUseByOther: false, healthFault: healthFault, probeFailure: probe)
    }

    static func isManifestRunning(_ m: ServiceManifest) -> Bool { observation(m).running }

    /// Probe only: never ownership or launch authority.
    static func healthResponds(_ m: ServiceManifest) -> Bool { healthProbe(m) == nil }

    /// Probe only: nil when healthy, otherwise why the check failed. Network
    /// checks (tcp and http) both wait the manifest's `timeout_seconds`.
    static func healthProbe(_ m: ServiceManifest, processes: ProcessSnapshotRound? = nil) -> HealthProbeFailure? {
        // A Hermes profile (#27), including an installed legacy pgrep or
        // launchd check read as one: answered from the gateway's state file,
        // never pgrep or launchctl. A Hermes launchd label whose profile
        // folder is not there stays a launchd check below (fix round 2).
        let round = processes?.hermes ?? HermesGatewayRound(cache: hermesGatewayStates)
        if let hermes = m.hermesProfileCheck(folder: round.folder) {
            let status = round.status(hermes, userHome: Paths.home, defaultHome: Paths.hermesHome)
            return status.isRunning ? nil : .hermesProfile(status.reason)
        }
        let hc = m.healthcheck
        switch hc.type {
        case .hermesProfile:
            return .invalidCheck // no profile: `hermesProfileCheck` answered above otherwise
        case .tcp:
            guard let port = hc.port, let nwPort = UInt16(exactly: port),
                  let timeout = normalizedProbeTimeout(hc.timeoutSeconds) else { return .invalidCheck }
            return tcpProbe(host: hc.host ?? "127.0.0.1", port: nwPort, timeout: timeout)
        case .http:
            guard let url = hc.url, let timeout = normalizedProbeTimeout(hc.timeoutSeconds) else { return .invalidCheck }
            return httpProbe(url, expect: hc.expectStatus ?? 200, timeout: timeout)
        case .pgrep, .pidfile, .launchd:
            return localCheckPasses(m, processes: processes) ? nil : .notFound
        }
    }

    /// The cheap local checks: a process pattern, a pid file or a launchd job.
    private static func localCheckPasses(_ m: ServiceManifest, processes: ProcessSnapshotRound?) -> Bool {
        let pidPath = manifestPidPath(m)
        let hc = m.healthcheck
        switch hc.type {
        case .tcp, .http, .hermesProfile:
            return false
        case .pgrep:
            let patterns = hc.patterns ?? []
            guard !patterns.isEmpty else { return false }
            // One pgrep per pattern, stopping as soon as the answer is known:
            // a missing pattern settles "all", a match settles "any". In a
            // status round, a pattern the round's own-user snapshot matches
            // launches no pgrep (#20).
            let alive = { (pattern: String) -> Bool in
                if let processes { return processes.patternAlive(pattern) }
                return !pidsMatchingCommand(pattern).isEmpty
            }
            return (hc.requireAll ?? true) ? patterns.allSatisfy(alive) : patterns.contains(where: alive)
        case .pidfile:
            let path = hc.path.map(expandTilde) ?? pidPath
            if path == pidPath { return ownedIdentity(m) != nil }
            guard let pid = pidFromFile(path, removeIfInvalid: false) else { return false }
            return isAlive(pid)
        case .launchd:
            guard let job = m.launchd else { return false }
            if let processes { return processes.launchdJobPID(job.label) != nil }
            return launchdJobPID(job.label) != nil
        }
    }

    /// Compares a listener with an observe-only item's recorded name: the
    /// kernel's process name (what lsof reports) or the executable basename,
    /// case-insensitively; a truncated kernel name may be a prefix.
    static func observedProcessMatches(_ pid: pid_t, _ expected: String?) -> Bool {
        guard let expected = expected?.lowercased(), !expected.isEmpty else { return true }
        var buffer = [CChar](repeating: 0, count: 256)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        let kernelName = length > 0 ? String(cString: buffer).lowercased() : nil
        let executable = executablePath(for: pid).map { ($0 as NSString).lastPathComponent.lowercased() }
        return [kernelName, executable].compactMap { $0 }.contains { name in
            name == expected || (name.count >= 15 && expected.hasPrefix(name))
        }
    }

    // MARK: - Switch manifests (shared desired-state file, no process)
    //
    // A `switch` manifest's whole start/stop action is writing a tiny JSON
    // desired-state file the owning app watches; liveness stays observed through
    // the healthcheck. No process is ever spawned, signaled, or port-stopped —
    // structurally, not by convention (the exec/stop code below is unreachable).

    private struct SwitchStateFile: Codable {
        var enabled: Bool
        var updatedAt: TimeInterval
        var source: String
    }

    private static func writeSwitchState(_ sw: SwitchControl, manifest m: ServiceManifest, enabled: Bool) {
        let pidPath = manifestPidPath(m)
        let logPath = manifestLogPath(m)
        let path = expandTilde(sw.stateFile)
        guard path.hasPrefix("/") else {
            logLaunchFailure(m.name, "switch state_file must be an absolute path: \(sw.stateFile)", logPath: logPath, pidPath: pidPath)
            return
        }
        let state = SwitchStateFile(
            enabled: enabled,
            updatedAt: Date().timeIntervalSince1970,
            source: sw.source ?? "services-hub"
        )
        do {
            let data = try JSONEncoder().encode(state)
            try PrivateFiles.atomicWrite(data, to: path)
            clearFault(pidPath: pidPath)
        } catch {
            logLaunchFailure(m.name, "couldn't write switch state file \(path): \(error.localizedDescription)", logPath: logPath, pidPath: pidPath)
        }
    }

    static func startManifest(_ m: ServiceManifest) {
        // Observe-only items own no control channel; nothing can be started.
        guard m.observe == nil else { return }
        if let sw = m.switchControl {
            writeSwitchState(sw, manifest: m, enabled: true)
            return
        }
        if let job = m.launchd {
            startLaunchdJob(job, manifest: m)
            return
        }
        let pidPath = manifestPidPath(m)
        let logPath = manifestLogPath(m)
        let command = expandTilde(m.command)

        // A live owned child suppresses duplicate spawns even while unhealthy.
        // Unrelated health must not fake a successful start.
        guard ownedIdentity(m) == nil else {
            clearFault(pidPath: pidPath)
            return
        }

        // Safety backstop (defense-in-depth with the form): never run a shell
        // command string, even from a hand-edited manifest dropped on disk.
        guard !CommandSafety.isShellCommandString(command: m.command, args: m.args) else {
            logLaunchFailure(m.name, "refused: shell command strings are not allowed (use an explicit program + args)", logPath: logPath, pidPath: pidPath)
            return
        }
        guard FileManager.default.isExecutableFile(atPath: command) else {
            logLaunchFailure(m.name, "command not executable: \(command)", logPath: logPath, pidPath: pidPath)
            return
        }

        var env = baseEnv()
        for (key, value) in m.env { env[key] = value }
        // Keychain-backed secrets override any same-named plaintext env and never
        // touch disk. A missing one faults the launch rather than starting the
        // service with a blank credential (which would just crash-loop).
        for name in m.secretEnv {
            guard let secret = ServiceSecrets.get(id: m.id, name: name), !secret.isEmpty else {
                logLaunchFailure(m.name, "missing Keychain secret for env var ‘\(name)’ — re-enter it in Edit ▸ Secrets", logPath: logPath, pidPath: pidPath)
                return
            }
            env[name] = secret
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: command)
        proc.arguments = m.args
        if let cwd = m.cwd { proc.currentDirectoryURL = URL(fileURLWithPath: expandTilde(cwd)) }
        proc.environment = env
        if m.resolvedMode == .supervised {
            guard let writer = RotatingServiceLog(path: logPath) else {
                recordFault("couldn't open a private bounded service log", pidPath: pidPath)
                return
            }
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            pipe.fileHandleForReading.readabilityHandler = { input in
                // Bound each read; disk failure discards output rather than
                // blocking the service or growing memory without limit.
                let data = (try? input.read(upToCount: 64 * 1_024)) ?? Data()
                if data.isEmpty {
                    input.readabilityHandler = nil
                    try? input.close()
                    writer.close()
                } else { writer.append(data) }
            }
            runAndRecordPid(proc, service: m.name, pidPath: pidPath, logPath: logPath, manifestFingerprint: fingerprint(m))
            try? pipe.fileHandleForWriting.close()
        } else {
            // Cooperative one-shot control keeps its existing output contract.
            guard let log = PrivateFiles.openLog(logPath) else {
                recordFault("couldn't open a private service log", pidPath: pidPath)
                return
            }
            proc.standardOutput = log
            proc.standardError = log
            runAndRecordPid(proc, service: m.name, pidPath: pidPath, logPath: logPath, manifestFingerprint: fingerprint(m))
            try? log.close()
        }
    }

    static func stopManifest(_ m: ServiceManifest) {
        guard m.observe == nil else { return }
        if let sw = m.switchControl {
            writeSwitchState(sw, manifest: m, enabled: false)
            return
        }
        if let job = m.launchd {
            stopLaunchdJob(job, manifest: m)
            return
        }
        let pidPath = manifestPidPath(m)
        // Only a persisted launch identity from our own spawn grants signal authority.
        // Port, pgrep, external pidfile and executable equality are never ownership.
        let candidates = ownedIdentity(m).map { [$0] } ?? []

        // Honor the manifest's stop spec: a "sigkill" strategy kills immediately;
        // otherwise SIGTERM and wait up to the configured (clamped) grace window
        // before waitForExit escalates to SIGKILL. Default 0.5s when unspecified.
        let signal = (m.stop?.strategy == "sigkill") ? SIGKILL : SIGTERM
        let signaled = candidates.filter { identity in
            guard isCurrentProcess(identity) else { return false }
            return kill(identity.pid, signal) == 0
        }
        let timeout = min(max(m.stop?.timeoutSeconds ?? 0.5, 0.1), 30)
        waitForExit(identities: Array(signaled), manifest: m, timeout: timeout)
        guard !candidates.contains(where: isCurrentProcess) else {
            recordFault("Owned process exit could not be confirmed; launch identity retained.", pidPath: pidPath)
            return
        }
        try? FileManager.default.removeItem(atPath: pidPath)
        clearFault(pidPath: pidPath)
    }

    /// Legacy schema helper for decoding tests only; never consulted by Stop.
    /// HTTP checks carry their port in the URL rather than `healthcheck.port`.
    static func stopFallbackPort(for manifest: ServiceManifest) -> Int? {
        switch manifest.healthcheck.type {
        case .tcp:
            return manifest.healthcheck.port
        case .http:
            return HealthCheck.port(fromURL: manifest.healthcheck.url)
        case .pgrep, .pidfile, .launchd, .hermesProfile:
            return nil
        }
    }

    /// Legacy schema helper for observation tests only; never consulted by Stop.
    static func externalPIDFilePath(for manifest: ServiceManifest) -> String? {
        guard manifest.healthcheck.type == .pidfile,
              let path = manifest.healthcheck.path else { return nil }
        return expandTilde(path)
    }

    /// Pure path comparison used by tests and by the live PID verification below.
    static func isManifestExecutable(_ executablePath: String, for manifest: ServiceManifest) -> Bool {
        canonicalExecutablePath(executablePath) == canonicalExecutablePath(expandTilde(manifest.command))
    }

    static func identityMatchesManifest(_ identity: ProcessIdentity, manifest: ServiceManifest) -> Bool {
        isManifestExecutable(identity.executablePath, for: manifest)
    }

    static func processIdentity(for pid: pid_t) -> ProcessIdentity? {
        guard let before = processStartIdentity(for: pid),
              let executable = executablePath(for: pid),
              let after = processStartIdentity(for: pid),
              before == after else { return nil }
        return ProcessIdentity(
            pid: pid,
            executablePath: canonicalExecutablePath(executable),
            startSeconds: before.seconds,
            startMicroseconds: before.microseconds
        )
    }

    private static func processStartIdentity(for pid: pid_t) -> (seconds: UInt64, microseconds: UInt64)? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return (UInt64(info.pbi_start_tvsec), UInt64(info.pbi_start_tvusec))
    }

    static func isCurrentProcess(_ identity: ProcessIdentity) -> Bool {
        processIdentity(for: identity.pid) == identity
    }

    private static func processMatchesManifest(_ pid: pid_t, manifest: ServiceManifest) -> ProcessIdentity? {
        guard let identity = processIdentity(for: pid), identityMatchesManifest(identity, manifest: manifest) else { return nil }
        return identity
    }

    private static func executablePath(for pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        // PROC_PIDPATHINFO_MAXSIZE is defined by the SDK as 4 * MAXPATHLEN,
        // but that macro is not imported into Swift.
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    private static func canonicalExecutablePath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func baseEnv() -> [String: String] {
        [
            "PATH": "\(Paths.home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            "HOME": Paths.home,
            "USER": ProcessInfo.processInfo.environment["USER"] ?? "",
            "LANG": "en_US.UTF-8",
        ]
    }

    private static func expandTilde(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }

    /// The wait for a tcp or http check: the manifest's `timeout_seconds`,
    /// 2 s when absent, capped at 5 s. Invalid values fail closed (nil).
    static let defaultProbeTimeout: TimeInterval = 2
    static let maximumProbeTimeout: TimeInterval = 5

    static func normalizedProbeTimeout(_ configured: TimeInterval?) -> TimeInterval? {
        let timeout = configured ?? defaultProbeTimeout
        guard timeout.isFinite, timeout > 0 else { return nil }
        return min(timeout, maximumProbeTimeout)
    }

    private final class HTTPStatusDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let expected: Int
        let timeout: TimeInterval
        let result: ProbeResult
        let semaphore: DispatchSemaphore

        init(expected: Int, timeout: TimeInterval, result: ProbeResult, semaphore: DispatchSemaphore) {
            self.expected = expected
            self.timeout = timeout
            self.result = result
            self.semaphore = semaphore
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let failure: HealthProbeFailure?
            if let status = (response as? HTTPURLResponse)?.statusCode {
                failure = status == expected ? nil : .unexpectedStatus(status)
            } else {
                failure = .connectionFailed("no HTTP response")
            }
            if result.complete(failure) { semaphore.signal() }
            completionHandler(.cancel) // Health is a status check, never a body download.
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if result.complete(Services.httpProbeFailure(error, timeout: timeout)) { semaphore.signal() }
        }
    }

    /// Only the error code is kept: URL errors can carry the request URL,
    /// which may hold a token, and diagnostics must never record it.
    static func httpProbeFailure(_ error: Error?, timeout: TimeInterval) -> HealthProbeFailure {
        guard let error = error as? URLError else { return .connectionFailed("no response") }
        switch error.code {
        case .timedOut: return .timedOut(seconds: timeout)
        case .cannotConnectToHost: return .refused
        default: return .connectionFailed("URL error \(error.code.rawValue)")
        }
    }

    /// Synchronous GET; nil iff the response status equals `expect`.
    private static func httpProbe(_ urlString: String, expect: Int, timeout: TimeInterval) -> HealthProbeFailure? {
        guard let url = URL(string: urlString) else { return .invalidCheck }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        let semaphore = DispatchSemaphore(value: 0)
        let result = ProbeResult()
        let delegate = HTTPStatusDelegate(expected: expect, timeout: timeout, result: result, semaphore: semaphore)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request)
        task.resume()
        if semaphore.wait(timeout: .now() + timeout + 0.5) == .timedOut {
            // Record the timeout before cancelling, so the cancellation
            // callback cannot be mistaken for the reason.
            _ = result.complete(.timedOut(seconds: timeout))
            task.cancel()
        }
        return result.read(timeout: timeout)
    }

    // MARK: - Helpers

    static func runAndRecordPid(_ proc: Process, service: String, pidPath: String, logPath: String, manifestFingerprint: String = "") {
        do {
            try proc.run()
        } catch {
            logLaunchFailure(service, "launch failed: \(error.localizedDescription)", logPath: logPath, pidPath: pidPath)
            return
        }

        guard writeOwnership(proc.processIdentifier, fingerprint: manifestFingerprint, to: pidPath) else {
            // This Process is our just-launched direct child, never an adopted
            // service. Do not leave it running without a recoverable PID record.
            // Retain its kernel identity across escalation to avoid PID reuse.
            let identity = processIdentity(for: proc.processIdentifier)
            if proc.isRunning { proc.terminate() }
            let termDeadline = ProcessInfo.processInfo.systemUptime + 0.25
            while proc.isRunning && ProcessInfo.processInfo.systemUptime < termDeadline { usleep(10_000) }
            if proc.isRunning, let identity, isCurrentProcess(identity) {
                kill(identity.pid, SIGKILL)
            }
            let killDeadline = ProcessInfo.processInfo.systemUptime + 1
            while proc.isRunning && ProcessInfo.processInfo.systemUptime < killDeadline { usleep(10_000) }
            let cleanup = proc.isRunning ? "; child exit could not be confirmed" : "; launched child stopped"
            logLaunchFailure(
                service,
                "couldn't persist PID record" + cleanup,
                logPath: logPath,
                pidPath: pidPath
            )
            return
        }
        clearFault(pidPath: pidPath)
    }

    static func pidFromFile(_ path: String, removeIfInvalid: Bool = true) -> pid_t? {
        guard let data = PrivateFiles.boundedRead(path, maxBytes: 64),
              let s = String(data: data, encoding: .utf8) else { return nil }
        guard let pid = parsePid(s) else {
            if removeIfInvalid { try? FileManager.default.removeItem(atPath: path) }
            return nil
        }
        return pid
    }

    struct OwnershipRecord: Codable {
        let identity: ProcessIdentity
        let manifestFingerprint: String
    }

    static func fingerprint(_ manifest: ServiceManifest) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return ManifestStore.sha256((try? encoder.encode(manifest)) ?? Data())
    }

    static func ownedIdentity(_ manifest: ServiceManifest) -> ProcessIdentity? {
        guard let data = PrivateFiles.boundedRead(manifestPidPath(manifest), maxBytes: 16_384, followSymlinks: false),
              let record = try? JSONDecoder().decode(OwnershipRecord.self, from: data),
              record.manifestFingerprint == fingerprint(manifest),
              record.identity.pid > 0, isCurrentProcess(record.identity) else { return nil }
        return record.identity
    }

    @discardableResult
    private static func writeOwnership(_ pid: pid_t, fingerprint: String, to path: String) -> Bool {
        guard pid > 0, let identity = processIdentity(for: pid) else { return false }
        do {
            let record = OwnershipRecord(identity: identity, manifestFingerprint: fingerprint)
            try PrivateFiles.atomicWrite(try JSONEncoder().encode(record), to: path)
            return true
        } catch {
            appendDiagnostic("PID write failed for \(path): \(error.localizedDescription)")
            return false
        }
    }

    private static func isAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) == 0
    }

    /// After SIGTERM, poll up to 500ms for graceful exit then SIGKILL stragglers.
    /// Ensures callers can rely on processes being dead when this returns —
    /// otherwise a follow-up start would race with the dying process via pgrep.
    private static func waitForExit(
        identities: [ProcessIdentity],
        manifest: ServiceManifest,
        timeout: TimeInterval = 0.5
    ) {
        guard !identities.isEmpty else { return }
        let pollInterval: TimeInterval = 0.05
        let maxIterations = Int(timeout / pollInterval)
        for _ in 0..<maxIterations {
            if !identities.contains(where: isCurrentProcess) { return }
            Thread.sleep(forTimeInterval: pollInterval)
        }
        for identity in identities
        where isCurrentProcess(identity) {
            kill(identity.pid, SIGKILL)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        while identities.contains(where: isCurrentProcess) && ProcessInfo.processInfo.systemUptime < deadline { usleep(10_000) }
    }

    static func parsePIDLines(_ data: Data) -> [pid_t]? {
        guard let out = String(data: data, encoding: .utf8) else { return nil }
        var result = Set<pid_t>()
        for line in out.split(whereSeparator: \.isNewline) {
            guard let pid = parsePid(String(line)) else { return nil }
            result.insert(pid)
        }
        return result.sorted()
    }

    static func boundedHelperOutput(
        executable: URL,
        arguments: [String],
        timeout: TimeInterval = 0.5,
        maxBytes: Int = 64 * 1_024,
        acceptedExitCodes: Set<Int32> = [0],
        onLaunch: ((pid_t) -> Void)? = nil,
        onBufferedBytes: ((Int) -> Void)? = nil
    ) -> Data? {
        BoundedProcessRunner.output(executable: executable, arguments: arguments,
                                    timeout: timeout, maxBytes: maxBytes,
                                    acceptedExitCodes: acceptedExitCodes,
                                    onLaunch: onLaunch, onBufferedBytes: onBufferedBytes)
    }

    /// Also a status round's fallback (`ProcessSnapshotRound`), unchanged.
    static func pidsMatchingCommand(_ pattern: String) -> [pid_t] {
        // "--" ends option parsing so a pattern that begins with a dash
        // (e.g. "--profile demo gateway run") matches instead of erroring.
        guard let data = boundedHelperOutput(
            executable: URL(fileURLWithPath: Paths.pgrep),
            arguments: ["-f", "--", pattern]
        ), let pids = parsePIDLines(data) else { return [] }
        return pids.filter { $0 != getpid() && isAlive($0) }
    }

    /// nil when the lookup itself failed (lsof did not answer in time, died,
    /// or printed something other than pid lines): that is "unknown", never
    /// "no listener". lsof exits 1 with no output when nothing listens.
    private static func pidsOnPort(_ port: Int) -> [pid_t]? {
        guard let data = boundedHelperOutput(
            executable: URL(fileURLWithPath: Paths.lsof),
            arguments: ["-nP", "-iTCP:\(port)", "-t", "-sTCP:LISTEN"],
            acceptedExitCodes: [0, 1]
        ) else { return nil }
        return parsePIDLines(data)
    }

    private static func parsePid(_ raw: String) -> pid_t? {
        guard let pid = pid_t(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 0
        else { return nil }
        return pid
    }

    /// One TCP connect, bounded by `timeout` (the manifest's, normalized by
    /// `normalizedProbeTimeout`). nil when the connection became ready.
    /// Network.framework parks a refused connect in `.waiting` and retries;
    /// a probe takes that as the answer instead of waiting out the timeout,
    /// so a closed port is reported promptly. `connection` is a test seam:
    /// production passes nil and gets a real `NWConnection`.
    static func tcpProbe(host: String, port: UInt16, timeout: TimeInterval,
                         connection: TCPProbeConnection? = nil) -> HealthProbeFailure? {
        guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              timeout.isFinite, timeout > 0,
              let nwPort = NWEndpoint.Port(rawValue: port) else { return .invalidCheck }
        let attempt = connection ?? NWProbeConnection(host: host, port: nwPort, timeout: timeout,
                                                      queue: networkCheckQueue)
        return TCPProbeRunner.run(attempt, timeout: timeout)
    }

    static func tcpProbeFailure(_ error: NWError, timeout: TimeInterval) -> HealthProbeFailure {
        if case .posix(let code) = error {
            switch code {
            case .ECONNREFUSED: return .refused
            case .ETIMEDOUT: return .timedOut(seconds: timeout)
            default: return .connectionFailed("POSIX \(code.rawValue)")
            }
        }
        return .connectionFailed(String(describing: error))
    }
}

/// The production TCP attempt: one `NWConnection`.
private final class NWProbeConnection: TCPProbeConnection, @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let timeout: TimeInterval

    init(host: String, port: NWEndpoint.Port, timeout: TimeInterval, queue: DispatchQueue) {
        connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        self.queue = queue
        self.timeout = timeout
    }

    func start(report: @escaping @Sendable (TCPProbeEvent) -> Void) {
        let timeout = timeout
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                report(.ready)
            case .waiting(let error), .failed(let error):
                report(.failed(Services.tcpProbeFailure(error, timeout: timeout)))
            case .cancelled:
                report(.cancelled)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func cancel() {
        connection.cancel()
        connection.stateUpdateHandler = nil
    }
}

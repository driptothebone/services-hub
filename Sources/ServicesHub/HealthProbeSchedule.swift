import Foundation

/// Which items a status tick re-probes. Each health check runs at most every
/// `interval_seconds` (clamped), so a watched app is not sent a connection on
/// every 2 s tick; between probes the last observation stands. Forced keys
/// (a user action, the window opening) probe now regardless.
enum HealthProbeSchedule {
    /// The status timer's period.
    static let tick: TimeInterval = 2
    static let minimumInterval: TimeInterval = 2
    static let maximumInterval: TimeInterval = 300
    /// Port and web checks open a connection to the watched app.
    static let networkDefaultInterval: TimeInterval = 5
    /// launchd checks launch `launchctl print` on every probe; pgrep checks
    /// share one in-process reading of our own processes per round and
    /// launch pgrep only for a pattern it does not match (#20). Neither runs
    /// on every 2 s tick. Opening the popover or window, and every
    /// start/stop, still probes at once.
    static let helperDefaultInterval: TimeInterval = 5
    /// Repeating-timer fires can land up to the timer's tolerance closer
    /// together than its period; without this slack a 2 s check would skip
    /// every other tick.
    static let slack: TimeInterval = 0.5

    /// Declared interval clamped to 2–300 s; when absent, 5 s for tcp/http and
    /// for pgrep and launchd checks, the tick rate for a pid file.
    static func interval(for manifest: ServiceManifest) -> TimeInterval {
        let check = manifest.healthcheck
        if let declared = check.intervalSeconds, declared.isFinite {
            return min(max(declared, minimumInterval), maximumInterval)
        }
        switch check.type {
        case .tcp, .http: return networkDefaultInterval
        // A hermes-profile check stats one state file per round (#27).
        case .pgrep, .launchd, .hermesProfile: return helperDefaultInterval
        case .pidfile: return tick
        }
    }

    /// Keys to probe at `now`: forced, never probed, or whose interval has elapsed.
    /// A wall clock set backwards probes at once rather than going quiet.
    static func due<Key: Hashable>(_ items: [(key: Key, manifest: ServiceManifest)],
                                   lastProbe: [Key: Date], now: Date,
                                   force: Set<Key> = []) -> Set<Key> {
        Set(items.compactMap { item in
            if force.contains(item.key) { return item.key }
            guard let last = lastProbe[item.key] else { return item.key }
            let elapsed = now.timeIntervalSince(last)
            return elapsed < 0 || elapsed + slack >= interval(for: item.manifest) ? item.key : nil
        })
    }
}

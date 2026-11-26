import Foundation

/// Why one health probe did not succeed. Diagnostics only: the reason is
/// logged, never shown as a status of its own. Foundation only (no Network
/// framework), so the hold policy and the TCP wait below are testable anywhere.
enum HealthProbeFailure: Equatable, Sendable {
    /// No answer within the manifest's `timeout_seconds` (normalized).
    case timedOut(seconds: Double)
    /// The connection was refused: nothing accepted on that address.
    case refused
    /// Any other connection error (unreachable, reset, ...).
    case connectionFailed(String)
    /// The web check answered with a different HTTP status.
    case unexpectedStatus(Int)
    /// The check itself cannot run (bad port, address or timeout).
    case invalidCheck
    /// A local check (pgrep, pid file, launchd) found no matching process or job.
    case notFound
    /// A Hermes profile check (#27) is not running: why, from the gateway's
    /// state file (`HermesProfileStatus.reason`, e.g. "parked").
    case hermesProfile(String)

    var reason: String {
        switch self {
        case .notFound: return "no matching process or job"
        case .hermesProfile(let why): return why
        case .timedOut(let seconds): return "timed out after \(formatSeconds(seconds)) s"
        case .refused: return "connection refused"
        case .connectionFailed(let detail): return "connection failed (\(detail))"
        case .unexpectedStatus(let status): return "unexpected HTTP status \(status)"
        case .invalidCheck: return "health check cannot run (invalid port, address or timeout)"
        }
    }

    private func formatSeconds(_ value: Double) -> String {
        guard value.isFinite, abs(value) < 1_000_000 else { return "?" }
        let tenths = (value * 10).rounded() / 10
        return tenths == tenths.rounded() ? String(Int(tenths)) : String(tenths)
    }
}

/// What the kernel listener table said about the item's port during a probe.
enum ListenerEvidence: Equatable, Sendable {
    /// Not a local network check; there is no listener to look at.
    case notApplicable
    /// A listener is present and attributed to this item.
    case attributed
    /// Nothing is listening on the port.
    case none
    /// Listeners are present but belong to some other program.
    case other
    /// The listener lookup (`lsof`) failed or timed out: unknown, not "none".
    case lookupFailed

    var reason: String {
        switch self {
        case .notApplicable: return "no listener check"
        case .attributed: return "its listener is still open"
        case .none: return "no listener on the port"
        case .other: return "the port is held by another process"
        case .lookupFailed: return "listener lookup failed"
        }
    }
}

/// One slow probe must not flip a live item to Stopped. A failed network
/// probe is held (the row keeps its last observed state) only while the item
/// WAS observed running and the evidence is inconclusive: its own listener is
/// still open, or the listener lookup itself failed. A port with no listener,
/// or a listener that belongs to another program, is reported at once. A held
/// miss never turns a stopped row into running, never starts, stops or adopts
/// anything, and after `consecutiveMissesBeforeStopped` misses in a row the
/// failure is reported as observed.
enum HealthProbeHold {
    static let consecutiveMissesBeforeStopped = 2

    struct Decision: Equatable {
        /// The running state to apply to the row.
        let running: Bool
        /// True when this probe's failure was held (row left as it was).
        let held: Bool
        /// Consecutive held misses after this probe.
        let misses: Int
    }

    /// Evidence that does not prove the item stopped.
    static func inconclusive(_ listener: ListenerEvidence) -> Bool {
        listener == .attributed || listener == .lookupFailed
    }

    static func decide(probeRunning: Bool, listener: ListenerEvidence,
                       wasRunning: Bool, misses: Int) -> Decision {
        if probeRunning { return Decision(running: true, held: false, misses: 0) }
        let next = max(misses, 0) + 1
        if wasRunning, inconclusive(listener), next < consecutiveMissesBeforeStopped {
            return Decision(running: true, held: true, misses: next)
        }
        return Decision(running: false, held: false, misses: 0)
    }

    /// One diagnostics line for a probe that matters: a held miss, a running
    /// item that is no longer reported running, or a recovery after a held
    /// miss. Routine probes of a stopped item log nothing.
    static func diagnostic(id: String, failure: HealthProbeFailure?, listener: ListenerEvidence,
                           wasRunning: Bool, previousMisses: Int, decision: Decision) -> String? {
        let why = [failure?.reason ?? "probe passed", listener.reason].joined(separator: "; ")
        if decision.held {
            return "health probe for \(id) missed (\(decision.misses) of \(consecutiveMissesBeforeStopped)): \(why); still shown running"
        }
        if wasRunning && !decision.running {
            return "health probe for \(id) failed: \(why); no longer reported running"
        }
        if decision.running && previousMisses > 0 {
            return "health probe for \(id) recovered after \(previousMisses) missed probe(s)"
        }
        return nil
    }
}

/// What one TCP connect attempt reports to the probe.
enum TCPProbeEvent: Equatable, Sendable {
    /// The connection was established.
    case ready
    /// The attempt failed or was refused; the failure names why.
    case failed(HealthProbeFailure)
    /// The attempt was cancelled (by the probe, after it already had an answer).
    case cancelled
}

/// One TCP connect attempt, as the probe sees it. Production wraps an
/// `NWConnection`; tests drive the wait with a connection that stays pending,
/// connects late or refuses, so no real network, backlog or timing luck is
/// involved (macOS loopback never leaves a connect pending).
protocol TCPProbeConnection: AnyObject {
    /// Starts connecting. `report` may be called from any thread, any number of times.
    func start(report: @escaping @Sendable (TCPProbeEvent) -> Void)
    /// Abandons the attempt. Safe to call after it already finished.
    func cancel()
}

/// The wait of a tcp health check: the first answer wins; no answer within
/// `timeout` is a timeout, never a success.
enum TCPProbeRunner {
    private final class Outcome: @unchecked Sendable {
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

        func read(timeout: TimeInterval) -> HealthProbeFailure? {
            lock.lock()
            defer { lock.unlock() }
            return completed ? failure : .timedOut(seconds: timeout)
        }
    }

    /// nil when the connection became ready. An invalid timeout is an invalid
    /// check, never a wait.
    static func run(_ connection: TCPProbeConnection, timeout: TimeInterval) -> HealthProbeFailure? {
        guard timeout.isFinite, timeout > 0 else { return .invalidCheck }
        let semaphore = DispatchSemaphore(value: 0)
        let outcome = Outcome()

        connection.start { event in
            let answer: HealthProbeFailure?
            switch event {
            case .ready: answer = nil
            case .failed(let failure): answer = failure
            case .cancelled: answer = .connectionFailed("cancelled")
            }
            if outcome.complete(answer) { semaphore.signal() }
        }

        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            // Record the timeout first: the cancel below reports `.cancelled`.
            _ = outcome.complete(.timedOut(seconds: timeout))
        }
        connection.cancel()
        return outcome.read(timeout: timeout)
    }
}

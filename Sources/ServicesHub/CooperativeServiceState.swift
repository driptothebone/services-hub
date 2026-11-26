import Foundation

/// Immutable identity for one exact manifest file generation. Service ids are user-facing
/// logical names and may be reused after edits or removal, so asynchronous work must match
/// all three fields before publishing into a row.
struct ManifestGeneration: Equatable, Hashable {
    let id: String
    let sourcePath: String
    let contentHash: String
    /// Device/inode identity for both the enabled entry and its resolved target.
    /// This changes even when an identical manifest is removed and re-added.
    let filesystemIdentity: String
}

/// Bounded retry policy. A brief healthy sample does not reset a crash loop;
/// only an explicit new user start resets the budget.
struct RespawnBudget {
    var attempts = 0
    var lastAttempt: Date? = nil
    static let ceiling = 5
    var exhausted: Bool { attempts >= Self.ceiling }
    var delay: TimeInterval { 10 * pow(2, Double(attempts)) }
    mutating func admit(now: Date) -> Bool {
        guard !exhausted else { return false }
        if let lastAttempt, now.timeIntervalSince(lastAttempt) < delay { return false }
        attempts += 1
        lastAttempt = now
        return true
    }
}

/// A one-shot lifecycle action requested by Services Hub. This is transient UI state,
/// never persisted desired state: another owner may start or stop the service later.
enum CooperativeServiceAction: Equatable {
    case start
    case stop
}

/// User-facing state derived from the latest observation plus one in-flight request.
enum CooperativeServiceDisplayState: Equatable {
    case running
    case starting
    case stopping
    case off
}

enum CooperativeServiceRequestOutcome: Equatable {
    case startNotObserved
    case stopNotObserved

    var message: String {
        switch self {
        case .startNotObserved:
            return "Start was requested, but the service is still stopped."
        case .stopNotObserved:
            return "Stop was requested, but the service is running. Its owner may have restarted it."
        }
    }
}

/// Separates observed process reality from a transient start/stop request.
/// Services Hub never turns this into a keep-running/keep-stopped policy.
struct CooperativeServiceState: Equatable {
    private(set) var running: Bool
    private(set) var requestedAction: CooperativeServiceAction?
    private(set) var requestID: UUID?

    init(running: Bool) {
        self.running = running
        self.requestedAction = nil
        self.requestID = nil
    }

    var canRequestAction: Bool { requestedAction == nil }

    var displayState: CooperativeServiceDisplayState {
        switch requestedAction {
        case .start: return .starting
        case .stop: return .stopping
        case nil: return running ? .running : .off
        }
    }

    /// Records exactly one action derived from current observed state.
    /// Repeated clicks while that action is pending are ignored.
    @discardableResult
    mutating func requestToggle() -> CooperativeServiceAction? {
        request(running ? .stop : .start)
    }

    @discardableResult
    mutating func request(_ action: CooperativeServiceAction) -> CooperativeServiceAction? {
        guard requestedAction == nil else { return nil }
        requestID = UUID()
        requestedAction = action
        return action
    }

    /// Applies a fresh observation. A request clears only when its requested outcome
    /// is observed; later external changes remain ordinary observed reality.
    mutating func observe(running: Bool) {
        self.running = running
        switch requestedAction {
        case .start where running:
            requestedAction = nil
            requestID = nil
        case .stop where !running:
            requestedAction = nil
            requestID = nil
        default:
            break
        }
    }

    /// Clears a failed or timed-out request without inventing a new observed state.
    mutating func cancelPendingRequest() {
        requestedAction = nil
        requestID = nil
    }

    /// Ends a request that never reached its observed target and reports that fact.
    /// The outcome is informational only; it does not trigger retries or enforcement.
    mutating func timeOutPendingRequest(id: UUID) -> CooperativeServiceRequestOutcome? {
        guard requestID == id, let requestedAction else { return nil }
        self.requestedAction = nil
        requestID = nil
        switch requestedAction {
        case .start: return running ? nil : .startNotObserved
        case .stop: return running ? .stopNotObserved : nil
        }
    }
}

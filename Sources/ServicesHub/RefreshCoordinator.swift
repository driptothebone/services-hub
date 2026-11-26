import Foundation

/// A repeating timer the coordinator can cancel; injectable so tests count
/// and fire timers on a fake clock instead of waiting.
protocol RefreshTimerHandle: AnyObject {
    func cancel()
}

protocol RefreshTimerScheduling: AnyObject {
    func schedule(every interval: TimeInterval, tolerance: TimeInterval, _ fire: @escaping () -> Void) -> RefreshTimerHandle
}

/// Production timers: main run loop, with tolerance so macOS can coalesce wakeups.
final class MainRunLoopTimers: RefreshTimerScheduling {
    private final class Handle: RefreshTimerHandle {
        let timer: Timer
        init(_ timer: Timer) { self.timer = timer }
        func cancel() { timer.invalidate() }
    }

    func schedule(every interval: TimeInterval, tolerance: TimeInterval, _ fire: @escaping () -> Void) -> RefreshTimerHandle {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in fire() }
        timer.tolerance = tolerance
        RunLoop.main.add(timer, forMode: .common)
        return Handle(timer)
    }
}

enum RefreshSurface: Hashable {
    case popover
    case window
}

/// When Services Hub does work (#28). Idle while the popover and window are
/// closed: no timer, no scan, no status probe. Opening one shows what is
/// already known and starts one background scan (unless one finished in the
/// last `reuseWindow` seconds) plus one status pass; while open, managed rows
/// keep today's status tick. Refresh scans now. "Refresh automatically" adds
/// one timer at the chosen interval that scans even while closed.
///
/// There is no exception: with both surfaces closed and auto-refresh off,
/// nothing runs, whatever the items are (a switched-on supervised item keeps
/// its persisted intent and is started or stopped by explicit actions, but is
/// not respawned from background polling).
///
/// Main thread only. The owner runs the work and reports a finished scan.
final class RefreshCoordinator {
    /// An open within this long after a scan reuses it instead of rescanning.
    static let reuseWindow: TimeInterval = 10

    private let timers: RefreshTimerScheduling
    private let now: () -> Date
    private let statusInterval: TimeInterval
    private let statusTolerance: TimeInterval
    /// False when the owner has no status probes (fixture states).
    private let statusEnabled: Bool
    private let startScan: () -> Void
    private let statusTick: () -> Void
    private let statusAll: () -> Void

    private(set) var openSurfaces = Set<RefreshSurface>()
    private(set) var autoRefresh: AutoRefresh = .off
    private(set) var lastScanAt: Date?
    private(set) var scanInFlight = false
    private var statusTimer: RefreshTimerHandle?
    private var autoTimer: RefreshTimerHandle?

    init(timers: RefreshTimerScheduling, now: @escaping () -> Date = Date.init,
         statusInterval: TimeInterval, statusTolerance: TimeInterval, statusEnabled: Bool,
         startScan: @escaping () -> Void, statusTick: @escaping () -> Void, statusAll: @escaping () -> Void) {
        self.timers = timers
        self.now = now
        self.statusInterval = statusInterval
        self.statusTolerance = statusTolerance
        self.statusEnabled = statusEnabled
        self.startScan = startScan
        self.statusTick = statusTick
        self.statusAll = statusAll
    }

    deinit {
        statusTimer?.cancel()
        autoTimer?.cancel()
    }

    var isOpen: Bool { !openSurfaces.isEmpty }
    /// Whether the status tick runs (and due-only status passes may probe):
    /// only while the popover or window is open.
    var watching: Bool { statusEnabled && isOpen }
    var statusTimerScheduled: Bool { statusTimer != nil }
    var autoRefreshScheduled: Bool { autoTimer != nil }

    /// The popover or window became visible.
    func opened(_ surface: RefreshSurface) {
        openSurfaces.insert(surface)
        updateStatusTimer()
        statusAll()
        if let last = lastScanAt, now().timeIntervalSince(last) >= 0, now().timeIntervalSince(last) < Self.reuseWindow { return }
        requestScan()
    }

    func closed(_ surface: RefreshSurface) {
        openSurfaces.remove(surface)
        updateStatusTimer()
    }

    /// Refresh button, `services-hub refresh`, the auto-refresh timer.
    func refreshNow() {
        statusAll()
        requestScan()
    }

    /// One background scan unless one is already running.
    func requestScan() {
        guard !scanInFlight else { return }
        scanInFlight = true
        startScan()
    }

    func scanFinished(at date: Date) {
        scanInFlight = false
        lastScanAt = date
    }

    /// A scan the owner ran elsewhere (the CLI's `scan` on the socket worker).
    func noteScan(at date: Date) { lastScanAt = date }

    func setAutoRefresh(_ value: AutoRefresh) {
        guard value != autoRefresh || (value.interval != nil) != (autoTimer != nil) else { return }
        autoRefresh = value
        autoTimer?.cancel()
        autoTimer = nil
        guard let interval = value.interval else { return }
        autoTimer = timers.schedule(every: interval, tolerance: interval / 10) { [weak self] in self?.refreshNow() }
    }

    private func updateStatusTimer() {
        if watching {
            guard statusTimer == nil else { return }
            statusTimer = timers.schedule(every: statusInterval, tolerance: statusTolerance) { [weak self] in self?.statusTick() }
        } else {
            statusTimer?.cancel()
            statusTimer = nil
        }
    }
}

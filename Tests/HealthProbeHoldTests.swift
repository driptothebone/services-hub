import Foundation

/// One slow probe must not show a live item as Stopped (issue #14), while a
/// closed port is still reported at once. Pure policy only: nothing is
/// probed, started or stopped. Builds with HealthProbeHold.swift alone.
@main
struct HealthProbeHoldTests {
    private static var failures: [String] = []
    private static var count = 0

    static func main() {
        testPassingProbeIsRunningAndClearsMisses()
        testSlowProbeOfLiveListenerIsHeldOnce()
        testSecondConsecutiveMissReportsStopped()
        testClosedPortStopsPromptly()
        testOtherProgramOnPortIsNotHeld()
        testLookupFailureIsInconclusive()
        testStoppedRowIsNeverMadeRunning()
        testNonNetworkCheckIsNotHeld()
        testRecoveryResetsTheCount()
        testDiagnosticsNameTheReason()
        testRoutineStoppedProbesLogNothing()
        testPendingConnectIsHeldForTheConfiguredTimeout()
        testBusyThenAcceptingConnects()
        testRefusalAnswersAtOnce()
        testLateAnswerAfterTimeoutIsIgnored()
        testInvalidTimeoutNeverWaits()

        if failures.isEmpty {
            print("HealthProbeHoldTests: PASS (\(count) checks)")
        } else {
            failures.forEach { fputs("FAIL: \($0)\n", stderr) }
            exit(1)
        }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        count += 1
        if !condition() { failures.append(message) }
    }

    private static func decide(_ probeRunning: Bool, _ listener: ListenerEvidence,
                               wasRunning: Bool, misses: Int = 0) -> HealthProbeHold.Decision {
        HealthProbeHold.decide(probeRunning: probeRunning, listener: listener, wasRunning: wasRunning, misses: misses)
    }

    static func testPassingProbeIsRunningAndClearsMisses() {
        let d = decide(true, .attributed, wasRunning: true, misses: 1)
        expect(d == .init(running: true, held: false, misses: 0), "a passing probe is running and clears held misses")
        expect(decide(true, .notApplicable, wasRunning: false).running, "a passing probe of a stopped row reports running")
    }

    static func testSlowProbeOfLiveListenerIsHeldOnce() {
        // The reported case: Visualizer busy, probe timed out, its listener still open.
        let d = decide(false, .attributed, wasRunning: true)
        expect(d.running, "one timed-out probe of a live listener stays running")
        expect(d.held, "that miss is held, not applied")
        expect(d.misses == 1, "the held miss is counted")
    }

    static func testSecondConsecutiveMissReportsStopped() {
        expect(HealthProbeHold.consecutiveMissesBeforeStopped == 2, "two consecutive misses before Stopped")
        let first = decide(false, .attributed, wasRunning: true)
        let second = decide(false, .attributed, wasRunning: first.running, misses: first.misses)
        expect(!second.running && !second.held, "a second consecutive miss is reported as observed")
        expect(second.misses == 0, "the count resets once the failure is applied")
        let third = decide(false, .attributed, wasRunning: second.running, misses: second.misses)
        expect(!third.running && !third.held, "a row already reported stopped stays stopped")
    }

    static func testClosedPortStopsPromptly() {
        let d = decide(false, .none, wasRunning: true)
        expect(!d.running && !d.held, "no listener on the port: Stopped on the first failed probe")
    }

    static func testOtherProgramOnPortIsNotHeld() {
        let d = decide(false, .other, wasRunning: true)
        expect(!d.running && !d.held, "a port taken over by another program is not held")
    }

    static func testLookupFailureIsInconclusive() {
        expect(HealthProbeHold.inconclusive(.lookupFailed), "a failed listener lookup is unknown, not 'no listener'")
        let d = decide(false, .lookupFailed, wasRunning: true)
        expect(d.running && d.held, "a failed lookup is held once for a running row")
        let again = decide(false, .lookupFailed, wasRunning: true, misses: d.misses)
        expect(!again.running, "a lookup failure that persists is reported")
    }

    static func testStoppedRowIsNeverMadeRunning() {
        for listener in [ListenerEvidence.attributed, .lookupFailed, .none, .other, .notApplicable] {
            let d = decide(false, listener, wasRunning: false)
            expect(!d.running && !d.held, "a failed probe never makes a stopped row running (\(listener))")
        }
        expect(!decide(false, .attributed, wasRunning: false, misses: -3).running, "a negative count cannot force a hold")
    }

    static func testNonNetworkCheckIsNotHeld() {
        let d = decide(false, .notApplicable, wasRunning: true)
        expect(!d.running && !d.held, "pgrep/pidfile/launchd and remote checks are not held")
    }

    static func testRecoveryResetsTheCount() {
        let held = decide(false, .attributed, wasRunning: true)
        let recovered = decide(true, .attributed, wasRunning: held.running, misses: held.misses)
        expect(recovered == .init(running: true, held: false, misses: 0), "a passing probe after a hold recovers")
        let laterMiss = decide(false, .attributed, wasRunning: true, misses: recovered.misses)
        expect(laterMiss.held, "a later isolated miss is held again (the count is per run of misses)")
    }

    static func testDiagnosticsNameTheReason() {
        let held = decide(false, .attributed, wasRunning: true)
        let heldLine = HealthProbeHold.diagnostic(id: "visualizer", failure: .timedOut(seconds: 2), listener: .attributed,
                                                  wasRunning: true, previousMisses: 0, decision: held) ?? ""
        expect(heldLine.contains("visualizer") && heldLine.contains("timed out after 2 s")
               && heldLine.contains("its listener is still open") && heldLine.contains("1 of 2")
               && heldLine.contains("still shown running"), "held miss logs id, timeout, listener and count: \(heldLine)")

        let refused = decide(false, .none, wasRunning: true)
        let refusedLine = HealthProbeHold.diagnostic(id: "visualizer", failure: .refused, listener: .none,
                                                     wasRunning: true, previousMisses: 0, decision: refused) ?? ""
        expect(refusedLine.contains("connection refused") && refusedLine.contains("no listener on the port")
               && refusedLine.contains("no longer reported running"), "drop logs refused vs no listener: \(refusedLine)")

        let lookup = HealthProbeHold.diagnostic(id: "x", failure: .timedOut(seconds: 1.5), listener: .lookupFailed,
                                                wasRunning: true, previousMisses: 0,
                                                decision: decide(false, .lookupFailed, wasRunning: true)) ?? ""
        expect(lookup.contains("timed out after 1.5 s") && lookup.contains("listener lookup failed"),
               "lookup failure and fractional timeout are named: \(lookup)")

        let recovered = HealthProbeHold.diagnostic(id: "x", failure: nil, listener: .attributed, wasRunning: true,
                                                   previousMisses: 1, decision: decide(true, .attributed, wasRunning: true, misses: 1)) ?? ""
        expect(recovered.contains("recovered after 1 missed probe"), "recovery is logged: \(recovered)")

        expect(HealthProbeFailure.unexpectedStatus(503).reason == "unexpected HTTP status 503", "HTTP status reason")
        expect(HealthProbeFailure.connectionFailed("POSIX 54").reason == "connection failed (POSIX 54)", "other errors keep their code")
        expect(HealthProbeFailure.timedOut(seconds: .infinity).reason == "timed out after ? s", "a non-finite timeout cannot crash the formatter")
    }

    static func testRoutineStoppedProbesLogNothing() {
        let d = decide(false, .none, wasRunning: false)
        expect(HealthProbeHold.diagnostic(id: "x", failure: .refused, listener: .none, wasRunning: false,
                                          previousMisses: 0, decision: d) == nil, "a stopped row's routine failures log nothing")
        let ok = decide(true, .attributed, wasRunning: true)
        expect(HealthProbeHold.diagnostic(id: "x", failure: nil, listener: .attributed, wasRunning: true,
                                          previousMisses: 0, decision: ok) == nil, "a routine passing probe logs nothing")
    }

    // MARK: TCP wait (issue #14), driven by scripted connections: no socket,
    // no backlog and no outside network, so a connect that stays pending is
    // exact on every OS (macOS loopback never leaves a real one pending).

    private final class ScriptedConnection: TCPProbeConnection, @unchecked Sendable {
        enum Script { case pending, readyAfter(TimeInterval), failed(HealthProbeFailure) }

        private let script: Script
        private let lock = NSLock()
        private var report: (@Sendable (TCPProbeEvent) -> Void)?
        private var cancels = 0
        private var starts = 0

        init(_ script: Script) { self.script = script }

        var cancelCount: Int { lock.lock(); defer { lock.unlock() }; return cancels }
        var startCount: Int { lock.lock(); defer { lock.unlock() }; return starts }

        func start(report: @escaping @Sendable (TCPProbeEvent) -> Void) {
            lock.lock(); self.report = report; starts += 1; lock.unlock()
            switch script {
            case .pending: break
            case .readyAfter(let delay):
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) { report(.ready) }
            case .failed(let failure): report(.failed(failure))
            }
        }

        /// Like NWConnection: cancelling reports `.cancelled`.
        func cancel() {
            lock.lock(); cancels += 1; let report = report; lock.unlock()
            report?(.cancelled)
        }
    }

    private static func timed(_ connection: ScriptedConnection, timeout: TimeInterval)
        -> (result: HealthProbeFailure?, waited: TimeInterval) {
        let start = Date()
        let result = TCPProbeRunner.run(connection, timeout: timeout)
        return (result, Date().timeIntervalSince(start))
    }

    static func testPendingConnectIsHeldForTheConfiguredTimeout() {
        let pending = ScriptedConnection(.pending)
        let (result, waited) = timed(pending, timeout: 0.8)
        expect(result == .timedOut(seconds: 0.8), "a connect that never answers times out with the reason (got \(String(describing: result)))")
        // The lower bound is exact (the wait cannot return early); the upper is generous.
        expect(waited >= 0.79, "a pending connect is held for the whole configured timeout (waited \(waited) s)")
        expect(waited < 2.0, "and not much longer (waited \(waited) s)")
        expect(pending.startCount == 1 && pending.cancelCount == 1, "the abandoned attempt is cancelled exactly once")

        let longer = timed(ScriptedConnection(.pending), timeout: 1.3)
        expect(longer.result == .timedOut(seconds: 1.3) && longer.waited >= 1.29,
               "a different timeout is honoured, not a fixed one (waited \(longer.waited) s)")
    }

    static func testBusyThenAcceptingConnects() {
        // A busy server: the connect is pending, then completes inside the timeout.
        let busy = ScriptedConnection(.readyAfter(0.4))
        let (result, waited) = timed(busy, timeout: 2)
        expect(result == nil, "a pending connect that completes within the timeout passes (got \(String(describing: result)))")
        expect(waited >= 0.39 && waited < 1.5, "it passes when the connect completes, not at the timeout (waited \(waited) s)")
        expect(busy.cancelCount == 1, "the finished attempt is released")
    }

    static func testRefusalAnswersAtOnce() {
        let refused = ScriptedConnection(.failed(.refused))
        let (result, waited) = timed(refused, timeout: 3)
        expect(result == .refused, "a refusal is reported as refused (got \(String(describing: result)))")
        expect(waited < 1, "a refusal does not wait out the timeout (waited \(waited) s)")
        let other = timed(ScriptedConnection(.failed(.connectionFailed("POSIX 51"))), timeout: 3)
        expect(other.result == .connectionFailed("POSIX 51") && other.waited < 1, "another error keeps its code and answers at once")
    }

    static func testLateAnswerAfterTimeoutIsIgnored() {
        let late = ScriptedConnection(.readyAfter(0.6))
        let (result, _) = timed(late, timeout: 0.3)
        expect(result == .timedOut(seconds: 0.3), "an answer after the timeout does not turn it into a pass")
        // The late `.ready` (and the `.cancelled` from the probe's own cancel)
        // fire after the result was read; they must be harmless.
        Thread.sleep(forTimeInterval: 0.5)
        expect(late.cancelCount == 1, "the late answer found a finished probe and nothing else happened")
    }

    static func testInvalidTimeoutNeverWaits() {
        for invalid in [0.0, -1.0, Double.nan, Double.infinity] {
            let connection = ScriptedConnection(.pending)
            let (result, waited) = timed(connection, timeout: invalid)
            expect(result == .invalidCheck && waited < 0.25 && connection.startCount == 0,
                   "invalid timeout \(invalid) fails closed without connecting or waiting")
        }
    }
}

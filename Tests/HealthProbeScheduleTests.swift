import Foundation

/// Health checks follow `interval_seconds` instead of every 2 s status tick:
/// defaults per check type, the 2–300 s clamp, forced probes, first probes and
/// the tick-jitter slack. Pure function only; nothing is probed.
@main
struct HealthProbeScheduleTests {
    private static var failures: [String] = []
    private static let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    static func main() {
        testStartupGrace()
        testLiveOwnedStartupGrace()
        testDefaults()
        testDeclaredIntervalIsClampedAndWins()
        testNeverProbedIsDue()
        testIntervalElapsed()
        testTickJitterDoesNotSkipCheapChecks()
        testHelperChecksSkipTicks()
        testForceOverridesInterval()
        testMixedItems()
        testClockSetBackwardsProbes()

        if failures.isEmpty {
            print("HealthProbeScheduleTests: PASS (11 tests)")
        } else {
            failures.forEach { fputs("FAIL: \($0)\n", stderr) }
            exit(1)
        }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { failures.append(message) }
    }

    private static func manifest(_ type: HealthCheck.Kind, interval: Double? = nil) -> ServiceManifest {
        ServiceManifest(id: "org.example.\(type.rawValue)", name: type.rawValue, command: "/usr/bin/true",
                        healthcheck: HealthCheck(type: type, host: "127.0.0.1", port: 8788,
                                                 intervalSeconds: interval))
    }

    private static func due(_ m: ServiceManifest, lastProbe: Date?, now: Date, force: Bool = false) -> Bool {
        let last: [String: Date] = lastProbe.map { ["k": $0] } ?? [:]
        return HealthProbeSchedule.due([(key: "k", manifest: m)], lastProbe: last, now: now,
                                       force: force ? ["k"] : []) == ["k"]
    }

    static func testStartupGrace() {
        let start = Date(timeIntervalSince1970: 1_000)
        let identity = Services.ProcessIdentity(pid: 123, executablePath: "/fixture", startSeconds: 1_000, startMicroseconds: 0)
        let m = ServiceManifest(id: "org.example.grace", name: "Grace", command: "/fixture", mode: .supervised,
            healthcheck: HealthCheck(type: .pidfile, startPeriodSeconds: 20))
        expect(!Services.healthFailure(m, healthy: false, owned: identity, now: start + 19), "failure during startup grace is not unhealthy")
        expect(Services.healthFailure(m, healthy: false, owned: identity, now: start + 20), "failed health becomes unhealthy at grace expiry")
        expect(!Services.healthFailure(m, healthy: true, owned: identity, now: start + 30), "successful health remains healthy")
        expect(!Services.healthFailure(m, healthy: false, owned: nil, now: start + 1), "missing child does not fabricate startup health")
        var cooperative = m
        cooperative.mode = .cooperative
        expect(!Services.healthFailure(cooperative, healthy: false, owned: identity, now: start + 30), "no supervised policy on cooperative service")
        var immediate = m
        immediate.healthcheck.startPeriodSeconds = nil
        expect(Services.healthFailure(immediate, healthy: false, owned: identity, now: start), "omitted grace means no delay")
        let restarted = Services.ProcessIdentity(pid: 124, executablePath: "/fixture", startSeconds: 1_050, startMicroseconds: 0)
        expect(!Services.healthFailure(m, healthy: false, owned: restarted, now: start + 51), "new child gets its own startup grace")
    }

    static func testLiveOwnedStartupGrace() {
        let home = ProcessInfo.processInfo.environment["SERVICES_HUB_HOME_DIRECTORY"]!
        let m = ServiceManifest(id: "org.example.grace-fixture", name: "Grace fixture", command: "/bin/sleep", args: ["15"],
            mode: .supervised, stop: StopSpec(timeoutSeconds: 0.2),
            healthcheck: HealthCheck(type: .pidfile, path: home + "/missing-health.pid", startPeriodSeconds: 60))
        Services.startManifest(m)
        defer { Services.stopManifest(m) }
        guard let identity = Services.ownedIdentity(m) else { failures.append("scratch child ownership not recorded"); return }
        let startedAt = Date(timeIntervalSince1970: Double(identity.startSeconds) + Double(identity.startMicroseconds) / 1_000_000)
        let starting = Services.observation(m, now: startedAt + 1)
        expect(!starting.running && starting.healthFault == nil, "real failed probe remains starting, never falsely running, during grace")
        let expired = Services.observation(m, now: startedAt + 61)
        expect(!expired.running && expired.healthFault != nil, "real failed probe surfaces unhealthy after grace")
        expect(Services.ownedIdentity(m) == identity, "health grace never restarts or replaces owned child")
    }

    static func testDefaults() {
        expect(HealthProbeSchedule.interval(for: manifest(.tcp)) == 5, "tcp defaults to 5 s")
        expect(HealthProbeSchedule.interval(for: manifest(.http)) == 5, "http defaults to 5 s")
        expect(HealthProbeSchedule.interval(for: manifest(.pidfile)) == 2, "pidfile (read in-process) stays at the 2 s tick")
        for helper in [HealthCheck.Kind.pgrep, .launchd] {
            expect(HealthProbeSchedule.interval(for: manifest(helper)) == 5, "\(helper) defaults to 5 s, not every tick (#20)")
        }
    }

    static func testDeclaredIntervalIsClampedAndWins() {
        expect(HealthProbeSchedule.interval(for: manifest(.tcp, interval: 30)) == 30, "declared tcp interval wins")
        expect(HealthProbeSchedule.interval(for: manifest(.pgrep, interval: 10)) == 10, "declared pgrep interval wins")
        expect(HealthProbeSchedule.interval(for: manifest(.tcp, interval: 0.1)) == 2, "below 2 s clamps up")
        expect(HealthProbeSchedule.interval(for: manifest(.tcp, interval: 0)) == 2, "zero clamps up")
        expect(HealthProbeSchedule.interval(for: manifest(.tcp, interval: -5)) == 2, "negative clamps up")
        expect(HealthProbeSchedule.interval(for: manifest(.http, interval: 86_400)) == 300, "above 300 s clamps down")
        expect(HealthProbeSchedule.interval(for: manifest(.tcp, interval: .infinity)) == 5, "non-finite falls back to default")
        expect(HealthProbeSchedule.interval(for: manifest(.tcp, interval: .nan)) == 5, "NaN falls back to default")
    }

    static func testNeverProbedIsDue() {
        expect(due(manifest(.tcp, interval: 300), lastProbe: nil, now: t0), "an item never probed is probed now")
    }

    static func testIntervalElapsed() {
        let tcp = manifest(.tcp) // 5 s, as the Voice Hub Network manifest declares
        expect(!due(tcp, lastProbe: t0, now: t0 + 2), "tcp is not re-probed on the next 2 s tick")
        expect(!due(tcp, lastProbe: t0, now: t0 + 4), "nor at 4 s")
        expect(due(tcp, lastProbe: t0, now: t0 + 6), "but is at 6 s")
        expect(due(tcp, lastProbe: t0, now: t0 + 5), "exactly the interval is due")
        let slow = manifest(.http, interval: 60)
        expect(!due(slow, lastProbe: t0, now: t0 + 58), "60 s check waits")
        expect(due(slow, lastProbe: t0, now: t0 + 60), "60 s check runs at 60 s")
        let clamped = manifest(.tcp, interval: 999)
        expect(due(clamped, lastProbe: t0, now: t0 + 300), "999 s is capped at 300 s")
    }

    static func testTickJitterDoesNotSkipCheapChecks() {
        let pidfile = manifest(.pidfile)
        // A repeating timer with 0.5 s tolerance can fire 1.5 s after a late fire.
        expect(due(pidfile, lastProbe: t0, now: t0 + 1.5), "early tick still probes a 2 s check")
        expect(!due(pidfile, lastProbe: t0, now: t0 + 1.0), "a burst within 1 s does not")
        let pgrep = manifest(.pgrep, interval: 2)
        expect(due(pgrep, lastProbe: t0, now: t0 + 1.5), "a declared 2 s pgrep check still runs on every tick")
    }

    /// #20: unchanged pgrep and launchd items no longer launch a helper on
    /// every 2 s tick; their 5 s default lands on every third tick.
    static func testHelperChecksSkipTicks() {
        for helper in [HealthCheck.Kind.pgrep, .launchd] {
            let m = manifest(helper)
            expect(!due(m, lastProbe: t0, now: t0 + 2) && !due(m, lastProbe: t0, now: t0 + 4), "\(helper) skips the 2 s and 4 s ticks")
            expect(due(m, lastProbe: t0, now: t0 + 4.5) && due(m, lastProbe: t0, now: t0 + 6), "\(helper) runs from 4.5 s (slack) on")
            // A 2 s timer for 30 s after a probe at t0.
            var last = t0
            var probes = 0
            for tick in stride(from: 2.0, through: 30, by: 2) where due(m, lastProbe: last, now: t0 + tick) {
                probes += 1
                last = t0 + tick
            }
            expect(probes == 5, "\(helper): 5 probes in 30 s instead of 15 (got \(probes))")
        }
    }

    static func testForceOverridesInterval() {
        let tcp = manifest(.tcp, interval: 300)
        expect(due(tcp, lastProbe: t0, now: t0 + 0.1, force: true), "a forced item probes at once")
        expect(!due(tcp, lastProbe: t0, now: t0 + 0.1), "the same item unforced waits")
    }

    static func testMixedItems() {
        let items: [(key: String, manifest: ServiceManifest)] = [
            ("voice", manifest(.tcp, interval: 5)),
            ("web", manifest(.http)),
            ("bot", manifest(.pidfile)),
            ("gateway", manifest(.launchd)),
            ("fresh", manifest(.tcp)),
            ("clicked", manifest(.tcp, interval: 120)),
        ]
        let last = ["voice": t0, "web": t0 + 1, "bot": t0, "gateway": t0, "clicked": t0]
        let result = HealthProbeSchedule.due(items, lastProbe: last, now: t0 + 4, force: ["clicked"])
        expect(result == ["bot", "fresh", "clicked"], "only due, new and forced items probe (got \(result.sorted()))")
        expect(HealthProbeSchedule.due(items, lastProbe: last, now: t0 + 4, force: ["missing"]) == ["bot", "fresh"],
               "forcing an unknown key adds nothing")
    }

    static func testClockSetBackwardsProbes() {
        expect(due(manifest(.tcp, interval: 300), lastProbe: t0, now: t0 - 3600),
               "a clock set back an hour does not silence the check")
    }
}

import Foundation

@main
struct CooperativeControlTests {
    private static var failures: [String] = []

    static func main() {
        testStoppedServiceRequestsOneStart()
        testRunningServiceRequestsOneStop()
        testMatchingObservationClearsPendingRequest()
        testExternalOverrideBecomesObservedReality()
        testPendingRequestDisablesDuplicateActions()
        testDisplayStateUsesObservedAndTransientState()
        testTimedOutStartReportsWithoutRetrying()
        testOverriddenStopReportsExternalOwnership()
        testStaleTimeoutCannotCancelNewRequest()
        testManifestGenerationRejectsSameIDReplacement()

        if failures.isEmpty {
            print("CooperativeControlTests: PASS (10 tests)")
        } else {
            failures.forEach { fputs("FAIL: \($0)\n", stderr) }
            exit(1)
        }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { failures.append(message) }
    }

    private static func testStoppedServiceRequestsOneStart() {
        var state = CooperativeServiceState(running: false)
        expect(state.requestedAction == nil, "stopped service begins without desired-state intent")
        expect(state.requestToggle() == .start, "stopped service requests start")
        expect(state.requestedAction == .start, "start request is transiently recorded")
        expect(state.requestToggle() == nil, "duplicate action is blocked while start is pending")
    }

    private static func testRunningServiceRequestsOneStop() {
        var state = CooperativeServiceState(running: true)
        expect(state.requestToggle() == .stop, "running service requests stop")
        expect(state.requestedAction == .stop, "stop request is transiently recorded")
        expect(state.requestToggle() == nil, "duplicate action is blocked while stop is pending")
    }

    private static func testMatchingObservationClearsPendingRequest() {
        var start = CooperativeServiceState(running: false)
        _ = start.requestToggle()
        start.observe(running: true)
        expect(start.running, "start confirmation updates observed state")
        expect(start.requestedAction == nil, "start confirmation clears transient request")

        var stop = CooperativeServiceState(running: true)
        _ = stop.requestToggle()
        stop.observe(running: false)
        expect(!stop.running, "stop confirmation updates observed state")
        expect(stop.requestedAction == nil, "stop confirmation clears transient request")
    }

    private static func testExternalOverrideBecomesObservedReality() {
        var state = CooperativeServiceState(running: true)
        _ = state.requestToggle()
        state.observe(running: false)
        expect(state.displayState == .off, "confirmed stop is shown as off")
        state.observe(running: true)
        expect(state.displayState == .running, "external restart is reflected instead of fought")
        expect(state.requestedAction == nil, "external restart does not recreate desired-state intent")
    }

    private static func testPendingRequestDisablesDuplicateActions() {
        var state = CooperativeServiceState(running: false)
        _ = state.requestToggle()
        state.observe(running: false)
        expect(state.requestedAction == .start, "unchanged observation keeps start pending")
        expect(!state.canRequestAction, "pending request disables duplicate control")
        state.cancelPendingRequest()
        expect(state.canRequestAction, "failed/timed-out request can be cleared without changing observation")
        expect(state.displayState == .off, "clearing request returns to observed state")
    }

    private static func testDisplayStateUsesObservedAndTransientState() {
        var stopped = CooperativeServiceState(running: false)
        expect(stopped.displayState == .off, "stopped observation is off")
        _ = stopped.requestToggle()
        expect(stopped.displayState == .starting, "start request is starting")

        var running = CooperativeServiceState(running: true)
        expect(running.displayState == .running, "running observation is running")
        _ = running.requestToggle()
        expect(running.displayState == .stopping, "stop request is stopping")
    }

    private static func testTimedOutStartReportsWithoutRetrying() {
        var state = CooperativeServiceState(running: false)
        _ = state.requestToggle()
        let requestID = state.requestID!
        expect(state.timeOutPendingRequest(id: requestID) == .startNotObserved, "unobserved start reports its outcome")
        expect(state.requestedAction == nil, "timed-out start does not become persistent intent")
        expect(state.displayState == .off, "timed-out start returns to observed state")
    }

    private static func testOverriddenStopReportsExternalOwnership() {
        var state = CooperativeServiceState(running: true)
        _ = state.requestToggle()
        let requestID = state.requestID!
        expect(state.timeOutPendingRequest(id: requestID) == .stopNotObserved, "overridden stop reports that service is running")
        expect(state.requestedAction == nil, "overridden stop does not keep killing the service")
        expect(state.displayState == .running, "overridden stop reflects current reality")
    }

    private static func testStaleTimeoutCannotCancelNewRequest() {
        var state = CooperativeServiceState(running: false)
        _ = state.requestToggle()
        let oldRequestID = state.requestID!
        state.observe(running: true)
        state.observe(running: false)
        _ = state.requestToggle()
        let newRequestID = state.requestID!

        expect(newRequestID != oldRequestID, "successive requests have distinct identities")
        expect(state.timeOutPendingRequest(id: oldRequestID) == nil, "old timeout cannot cancel a newer request of the same action")
        expect(state.requestedAction == .start, "newer request remains pending after stale timeout")
    }

    private static func testManifestGenerationRejectsSameIDReplacement() {
        let original = ManifestGeneration(id: "worker", sourcePath: "/tmp/worker.json", contentHash: "old", filesystemIdentity: "link:1:target:1")
        let same = ManifestGeneration(id: "worker", sourcePath: "/tmp/worker.json", contentHash: "old", filesystemIdentity: "link:1:target:1")
        let edited = ManifestGeneration(id: "worker", sourcePath: "/tmp/worker.json", contentHash: "new", filesystemIdentity: "link:1:target:1")
        let byteIdenticalReadd = ManifestGeneration(id: "worker", sourcePath: "/tmp/worker.json", contentHash: "old", filesystemIdentity: "link:2:target:2")
        let readdedElsewhere = ManifestGeneration(id: "worker", sourcePath: "/tmp/readded.json", contentHash: "old", filesystemIdentity: "link:1:target:1")

        expect(original == same, "unchanged manifest generation remains eligible for status publication")
        expect(original != edited, "same-id edited manifest is a new generation")
        expect(original != byteIdenticalReadd, "byte-identical remove/re-add is a new filesystem generation")
        expect(original != readdedElsewhere, "same-id manifest from another path is a new generation")
    }
}

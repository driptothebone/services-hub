import Foundation

@main
struct ControlMainActorTests {
    @MainActor
    static func main() async throws {
        let request = try ControlRequest.parse(["status"])
        let bridge = ControlMainActorBridge()
        let reply = await Task.detached {
            bridge.answer(request) {
                MainActor.preconditionIsolated()
                return .success("status", .bool(true))
            }
        }.value
        precondition(reply.ok)
        blockedActor(request)
        // Expired queued jobs must not read state when the actor becomes available.
        try await Task.sleep(nanoseconds: 50_000_000)
        print("Control main-actor dispatch/deadline tests passed")
    }

    @MainActor
    static func blockedActor(_ request: ControlRequest) {
        let bridge = ControlMainActorBridge()
        let completed = DispatchSemaphore(value: 0)
        for _ in 0..<8 {
            DispatchQueue.global().async {
                let result = bridge.answer(request) { fatalError("Expired job accessed app state") }
                precondition(result.error?.exit == 3)
                completed.signal()
            }
        }
        // Intentionally hold the actor. Worker deadline and bounded queued jobs
        // must still complete, without needing the actor to drain first.
        for _ in 0..<8 { precondition(completed.wait(timeout: .now() + 2) == .success) }
    }
}

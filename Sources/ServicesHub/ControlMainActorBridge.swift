import Foundation

/// Bounded bridge into the app's state owner. The limit includes timed-out jobs
/// still queued on the main actor, so a blocked UI cannot accumulate tasks.
// All shared admission state is held by the thread-safe semaphore; reply boxes
// use scoped locks and app reads are main-actor isolated.
final class ControlMainActorBridge: @unchecked Sendable {
    private let slots = DispatchSemaphore(value: 4)
    private final class ReplyBox {
        let lock = NSLock()
        var value: ControlEnvelope?
    }
    func answer(_ request: ControlRequest, snapshot: @escaping @MainActor () -> ControlEnvelope) -> ControlEnvelope {
        guard slots.wait(timeout: .now()) == .success else { return .failure(request.command, .timeout) }
        let box = ReplyBox()
        let ready = DispatchSemaphore(value: 0)
        let expires = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
        let slots = self.slots
        Task { @MainActor in
            defer { slots.signal(); ready.signal() }
            guard DispatchTime.now().uptimeNanoseconds < expires else { return }
            let value = snapshot()
            box.lock.withLock { box.value = value }
        }
        guard ready.wait(timeout: .now() + 1) == .success else { return .failure(request.command, .timeout) }
        return box.lock.withLock { box.value ?? .failure(request.command, .timeout) }
    }
}

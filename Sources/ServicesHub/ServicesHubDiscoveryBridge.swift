import Foundation
import Darwin

/// The dashboard bridge is a command-line helper bundled inside Services Hub. It is
/// intentionally request-only: no URL listener, no state writes, no app activation.
@main
struct ServicesHubDiscoveryBridge {
    private static let maximumInputBytes = 4 * 1024

    static func main() {
        guard let input = readRequest(),
              let request = try? JSONDecoder().decode(DashboardDiscoveryRequest.self, from: input),
              request.schemaVersion == ServiceDiscoveryScanner.schemaVersion,
              request.product == ServiceDiscoveryScanner.product,
              request.request == "scan" else {
            write(DashboardDiscoveryResponse(schemaVersion: ServiceDiscoveryScanner.schemaVersion, product: ServiceDiscoveryScanner.product, results: [], error: "invalid_request"))
            exit(64)
        }
        write(DashboardDiscoveryResponse(schemaVersion: ServiceDiscoveryScanner.schemaVersion, product: ServiceDiscoveryScanner.product, results: DashboardDiscoveryResponse.fitted(ServiceDiscoveryScanner.live().scan()), error: nil))
    }


    /// A pipe that never closes must not hold a dashboard helper forever. Read at
    /// most one byte beyond the protocol cap and use a monotonic two-second deadline.
    private static func readRequest() -> Data? {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        var input = Data()
        var buffer = [UInt8](repeating: 0, count: maximumInputBytes + 1)
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return nil }
            var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(remaining * 1_000))
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { return nil }
            let count = Darwin.read(STDIN_FILENO, &buffer, maximumInputBytes - input.count + 1)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0, count <= maximumInputBytes - input.count else { return nil }
            if count == 0 { return input }
            input.append(contentsOf: buffer.prefix(count))
        }
    }

    private static func write(_ response: DashboardDiscoveryResponse) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(response), data.count <= 128 * 1024 else { exit(70) }
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
}

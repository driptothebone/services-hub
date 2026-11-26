import XCTest
@testable import ServicesHubLinuxKit

/// Runs on every platform (#40). The Linux-only files compile to nothing on
/// macOS, so this keeps `swift test` there running real shared-core code
/// instead of an empty test bundle.
final class SharedCoreTests: XCTestCase {
    func testSharedCoreParsesLaunchctlListOnEveryPlatform() {
        let text = "PID\tStatus\tLabel\n123\t0\tcom.example.worker\n-\t0\tcom.example.idle\n"
        XCTAssertEqual(ServiceDiscoveryScanner.parseLaunchctlList(text), [
            ServiceDiscoveryScanner.LaunchdJob(label: "com.example.worker", pid: 123),
            ServiceDiscoveryScanner.LaunchdJob(label: "com.example.idle", pid: nil),
        ])
    }
}

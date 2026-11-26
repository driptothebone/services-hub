import Foundation

@main
struct IsolatedPathsTests {
    static func main() {
        guard let expected = ProcessInfo.processInfo.environment["SERVICES_HUB_HOME_DIRECTORY"] else {
            fatalError("SERVICES_HUB_HOME_DIRECTORY is required for this test")
        }
        let failures = [
            Paths.home == expected ? nil : "Paths.home did not use the override",
            Paths.pluginsRoot == expected + "/.config/services-hub" ? nil : "plugin root escaped the override",
            WidgetSharedStore.fileURL.path == expected + "/.config/services-hub/status.json" ? nil : "widget snapshot escaped the override",
        ].compactMap { $0 }

        guard failures.isEmpty else {
            for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            exit(1)
        }
        print("IsolatedPathsTests: PASS (3 checks)")
    }
}
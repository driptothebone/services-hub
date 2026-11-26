import Foundation
import Darwin

/// End-to-end contract tests for `switch` manifests: start/stop writes the shared
/// desired-state file (in the exact `{enabled, updatedAt, source}` schema owners
/// another app watch), never touches a process, and faults instead of writing
/// through a relative path.
@main
struct SwitchRuntimeTests {
    private static var failures: [String] = []

    struct StateFile: Codable {
        var enabled: Bool
        var updatedAt: TimeInterval
        var source: String
    }

    static func main() {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("switch-runtime-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let statePath = scratch.appendingPathComponent("owner/state.json").path

        let id = "com.example.switch-runtime-test-\(UUID().uuidString.prefix(8))"
        let manifest = ServiceManifest(
            id: id,
            name: "Switch Runtime Test",
            command: "",
            switchControl: SwitchControl(stateFile: statePath),
            healthcheck: HealthCheck(type: .tcp, host: "127.0.0.1", port: 1)
        )

        Services.logPath = scratch.appendingPathComponent("runtime-diagnostics.log").path
        expect(Services.logFilePath(for: manifest).hasPrefix(Paths.home + "/"),
               "service runtime files are isolated beneath the selected home")
        testPrivateFiles(in: scratch)
        Services.startManifest(manifest)
        let afterStart = read(statePath)
        expect(afterStart?.enabled == true, "start writes enabled=true")
        expect(mode(statePath) == 0o600, "switch state is owner-only")
        expect(mode((statePath as NSString).deletingLastPathComponent) == 0o700,
               "new switch parent is owner-only")
        expect(afterStart?.source == "services-hub", "source defaults to services-hub")
        expect(Services.manifestFault(manifest) == nil, "successful start records no fault")

        Services.stopManifest(manifest)
        let afterStop = read(statePath)
        expect(afterStop?.enabled == false, "stop writes enabled=false")
        expect((afterStop?.updatedAt ?? 0) >= (afterStart?.updatedAt ?? .infinity),
               "stop refreshes updatedAt")

        // A relative state_file must fault, not write somewhere surprising.
        let badID = "com.example.switch-runtime-bad-\(UUID().uuidString.prefix(8))"
        let bad = ServiceManifest(
            id: badID,
            name: "Switch Bad Path",
            command: "",
            switchControl: SwitchControl(stateFile: "relative/state.json"),
            healthcheck: HealthCheck(type: .tcp, host: "127.0.0.1", port: 1)
        )
        Services.startManifest(bad)
        expect(Services.manifestFault(bad)?.contains("absolute") == true,
               "relative state_file faults the request")
        expect(mode(Paths.runtimeDirectory) == 0o700, "runtime directory is owner-only")
        let faultPath = "\(Paths.runtimeDirectory)/serviceshub-\(ManifestStore.fileStem(bad.id)).pid.fault"
        expect(mode(faultPath) == 0o600, "fault state is owner-only")
        cleanupRuntimeFiles(for: bad)
        cleanupRuntimeFiles(for: manifest)

        if failures.isEmpty {
            print("SwitchRuntimeTests: PASS")
        } else {
            failures.forEach { fputs("FAIL: \($0)\n", stderr) }
            exit(1)
        }
    }

    private static func mode(_ path: String) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]) as? Int
    }

    private static func testPrivateFiles(in scratch: URL) {
        let fm = FileManager.default
        try! fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        let victim = scratch.appendingPathComponent("victim")
        try! Data("untouched".utf8).write(to: victim)
        let link = scratch.appendingPathComponent("log-link")
        try! fm.createSymbolicLink(at: link, withDestinationURL: victim)
        Diagnostics.log("must not escape", to: link.path)
        expect(fm.contents(atPath: victim.path) == Data("untouched".utf8),
               "diagnostic writer refuses symlinks without changing the target")
        let hardlink = scratch.appendingPathComponent("log-hardlink")
        try! fm.linkItem(at: victim, to: hardlink)
        Diagnostics.log("must not escape", to: hardlink.path)
        expect(fm.contents(atPath: victim.path) == Data("untouched".utf8),
               "diagnostic writer refuses multiply-linked files")
        // Atomic state writes replace links, never overwrite linked external data.
        let stateLink = scratch.appendingPathComponent("state-link")
        try! fm.createSymbolicLink(at: stateLink, withDestinationURL: victim)
        try! PrivateFiles.atomicWrite(Data("private state".utf8), to: stateLink.path)
        expect(fm.contents(atPath: victim.path) == Data("untouched".utf8),
               "atomic state writes never follow a final symlink")
        expect(mode(stateLink.path) == 0o600, "replacement state has private permissions")
        let fifo = scratch.appendingPathComponent("log-fifo")
        expect(mkfifo(fifo.path, 0o600) == 0, "log FIFO fixture created")
        expect(PrivateFiles.openLog(fifo.path) == nil, "log writer refuses a FIFO without blocking")
        let log = scratch.appendingPathComponent("diagnostic.log")
        Diagnostics.log("private diagnostic", to: log.path)
        expect(mode(log.path) == 0o600, "diagnostic logs are owner-only")
        try! fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: log.path)
        Diagnostics.log("repair old mode", to: log.path)
        expect(mode(log.path) == 0o600, "existing diagnostic log permissions are repaired")
        Diagnostics.log(String(repeating: "x", count: 2 * 1_024 * 1_024), to: log.path)
        expect((fm.contents(atPath: log.path)?.count ?? Int.max) <= 1_024 * 1_024,
               "diagnostic logs have a hard size bound")
        ManifestStore.ensureScaffold()
        WidgetSharedStore.write(.init(updatedAt: Date(), rows: []))
        expect(mode(WidgetSharedStore.fileURL.path) == 0o600, "widget snapshot is owner-only")
    }

    private static func read(_ path: String) -> StateFile? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? JSONDecoder().decode(StateFile.self, from: data)
    }

    private static func cleanupRuntimeFiles(for m: ServiceManifest) {
        let stem = ManifestStore.fileStem(m.id)
        for ext in ["pid", "log", "pid.fault"] {
            try? FileManager.default.removeItem(atPath: "\(Paths.runtimeDirectory)/serviceshub-\(stem).\(ext)")
        }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { failures.append(message) }
    }
}

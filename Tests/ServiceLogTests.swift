import Foundation

@main
struct ServiceLogTests {
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }
    static func main() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SERVICES_HUB_HOME_DIRECTORY"]!)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appendingPathComponent("bounded.log").path
        let writer = RotatingServiceLog(path: path, limit: 32)!
        expect(writer.append(Data(repeating: 65, count: 80)), "oversized chunk is streamed with rotation")
        writer.close()
        expect(PrivateFiles.boundedRead(path) == Data(repeating: 65, count: 16), "current log capped")
        expect(PrivateFiles.boundedRead(path + ".1") == Data(repeating: 65, count: 32), "one capped rotated log retained")
        expect(!FileManager.default.fileExists(atPath: path + ".2"), "only one archive")
        let reopened = RotatingServiceLog(path: path, limit: 32)!
        expect(reopened.append(Data(repeating: 66, count: 32)), "reopen continues bounded log")
        reopened.close()
        expect(PrivateFiles.boundedRead(path)?.count == 16, "reopened current stays bounded")
        let link = root.appendingPathComponent("link.log").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: path)
        expect(RotatingServiceLog(path: link) == nil, "refuse symlink log")

        let overlapPath = root.appendingPathComponent("overlap.log").path
        let first = RotatingServiceLog(path: overlapPath, limit: 32)!
        let second = RotatingServiceLog(path: overlapPath, limit: 32)!
        expect(first.append(Data(repeating: 67, count: 24)) && second.append(Data(repeating: 68, count: 24)), "overlapping drains both append")
        expect((PrivateFiles.boundedRead(overlapPath)?.count ?? Int.max) <= 32, "overlapping writers cannot exceed cap")
        expect(first.append(Data(repeating: 69, count: 20)), "earlier drain can follow a later rotation")
        expect((PrivateFiles.boundedRead(overlapPath + ".1")?.count ?? Int.max) <= 32, "earlier writer never grows renamed archive")
        first.close(); second.close()

        // Only this harmless supervised fixture is launched; no launchd/gateway/defaults.
        let script = root.appendingPathComponent("output-fixture.sh")
        try "#!/bin/sh\n/usr/bin/printf 'stdout\\nstderr\\n'\n/bin/dd if=/dev/zero bs=1048576 count=25 2>/dev/null\n/usr/bin/printf 'stderr-tail' >&2\n".write(to: script, atomically: true, encoding: .utf8)
        let manifest = ServiceManifest(id: "org.example.log-fixture", name: "Output fixture", command: "/bin/sh", args: [script.path], mode: .supervised,
            healthcheck: HealthCheck(type: .pidfile))
        Services.startManifest(manifest)
        defer { Services.stopManifest(manifest) }
        let log = Services.logFilePath(for: manifest)
        let deadline = Date().addingTimeInterval(10)
        var data: Data?
        repeat {
            data = PrivateFiles.boundedRead(log, maxBytes: RotatingServiceLog.maximumBytes)
            if data?.suffix(11) == Data("stderr-tail".utf8) { break }
            usleep(20_000)
        } while Date() < deadline
        expect(data?.suffix(11) == Data("stderr-tail".utf8), "live stdout/stderr pipe drains through rotations")
        expect((data?.count ?? Int.max) <= RotatingServiceLog.maximumBytes, "live current log capped at 10 MiB")
        expect(PrivateFiles.boundedRead(log + ".1", maxBytes: RotatingServiceLog.maximumBytes)?.count == RotatingServiceLog.maximumBytes, "live archive capped at 10 MiB")
        print("ServiceLogTests: PASS (14 checks; scratch supervised fixture only)")
    }
}

import Foundation
import Darwin

@main
struct ControlSocketTests {
    static func main() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!).appendingPathComponent("ctl-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("s").path
        let request = try ControlRequest.parse(["status"])
        do { _ = try ControlSocket.call(request, path: path); fatalError("missing socket accepted") }
        catch let e as ControlFailure { precondition(e.exit == 3) }
        let row = ControlServiceSnapshot(id: "org.example.worker", mode: "supervised", kind: "daemon", trusted: true, wanted: true, running: true, fault: false, pending: nil, observedAt: Date())
        let server = ControlSocketServer(path: path) { req in ControlSnapshot(services: [row]).reply(req) }
        try server.start()
        defer { server.stop() }
        var st = stat()
        precondition(lstat(path, &st) == 0 && st.st_mode & 0o777 == 0o600)
        let reply = try ControlSocket.call(request, path: path)
        precondition(reply.ok)
        let second = ControlSocketServer(path: path) { req in .success(req.command, .null) }
        do { try second.start(); fatalError("duplicate server accepted") }
        catch let e as ControlFailure { precondition(e.exit == 4) }
        let afterDuplicate = try ControlSocket.call(request, path: path)
        precondition(afterDuplicate.ok)
        chmod(path, 0o666)
        do { _ = try ControlSocket.call(request, path: path); fatalError("public socket accepted") }
        catch let e as ControlFailure { precondition(e.exit == 4) }
        chmod(path, 0o600)
        chmod(root.path, 0o755)
        do { _ = try ControlSocket.call(request, path: path); fatalError("public directory accepted") }
        catch let e as ControlFailure { precondition(e.exit == 4) }
        chmod(root.path, 0o700)
        let alias = root.appendingPathComponent("alias").path
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: root.path)
        do { _ = try ControlSocket.call(request, path: alias + "/s"); fatalError("symlink accepted") }
        catch let e as ControlFailure { precondition(e.exit == 4) }
        func connectRaw() throws -> Int32 {
            let fd = try ControlSocket.descriptor()
            let result = try ControlSocket.withAddress(path) { connect(fd, $0, $1) }
            precondition(result == 0)
            return fd
        }
        for payload in [Data("GET / HTTP/1.1".utf8), Data(repeating: 65, count: ControlSocket.requestLimit + 1)] {
            let fd = try connectRaw()
            defer { close(fd) }
            try ControlSocket.send(payload, fd: fd, limit: 20000, until: ControlSocket.deadline())
            let data = try ControlSocket.receive(fd: fd, limit: ControlSocket.responseLimit, until: ControlSocket.deadline())
            let error = try JSONDecoder().decode(ControlEnvelope.self, from: data)
            precondition(!error.ok && error.error?.exit == 1)
        }
        let idle = try connectRaw()
        let started = Date()
        do {
            _ = try ControlSocket.receive(fd: idle, limit: 1000, until: ControlSocket.deadline() + 1_000_000_000)
            fatalError("idle client never expired")
        } catch { precondition(Date().timeIntervalSince(started) < 4.5) }
        close(idle)
        if CommandLine.arguments.count > 1 {
            for args in [["status"], ["list"], ["show", "org.example.worker"], ["doctor"], ["show", "org.example.missing"]] {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
                process.arguments = args + ["--json"]
                process.environment = ProcessInfo.processInfo.environment.merging(["SERVICES_HUB_CONTROL_SOCKET": path]) { _, new in new }
                let output = Pipe()
                let errors = Pipe()
                process.standardOutput = output
                process.standardError = errors
                try process.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let reply = try JSONDecoder().decode(ControlEnvelope.self, from: data)
                precondition(process.terminationStatus == (args.last == "org.example.missing" ? 6 : 0))
                precondition(reply.command == args[0])
                precondition(errors.fileHandleForReading.readDataToEndOfFile().isEmpty)
                precondition(!String(decoding: data, as: UTF8.self).contains(root.path))
            }
        }
        server.stop()
        // Exercise actual getpeereid against a real connection; the injected expected
        // UID is deliberately different (no root account or setuid test required).
        let refusing = ControlSocketServer(path: path, expectedUID: geteuid() + 1) { _ in fatalError("wrong peer dispatched") }
        try refusing.start()
        defer { refusing.stop() }
        do { _ = try ControlSocket.call(request, path: path); fatalError("wrong UID accepted") }
        catch let e as ControlFailure { precondition(e.exit == 4) }
        refusing.stop()
        let huge = ControlSocketServer(path: path) { req in
            .success(req.command, .string(String(repeating: "x", count: ControlSocket.responseLimit + 1)))
        }
        try huge.start()
        let oversized = try ControlSocket.call(request, path: path)
        precondition(oversized.error == .tooLarge)
        huge.stop()

        // Recover a dead socket, but preserve an unrelated regular file.
        let dead = try ControlSocket.descriptor()
        let bound = try ControlSocket.withAddress(path) { bind(dead, $0, $1) }
        precondition(bound == 0)
        chmod(path, 0o600)
        close(dead)
        try server.start()
        let recovered = try ControlSocket.call(request, path: path)
        precondition(recovered.ok)
        server.stop()
        try Data("do-not-replace".utf8).write(to: URL(fileURLWithPath: path))
        do { try server.start(); fatalError("foreign file replaced") }
        catch let e as ControlFailure { precondition(e.exit == 4) }
        let preserved = try String(contentsOfFile: path, encoding: .utf8)
        precondition(preserved == "do-not-replace")
        unlink(path)
        // A symlinked lifetime lock must not be followed or chmodded.
        let lockPath = root.appendingPathComponent("owner.lock").path
        unlink(lockPath)
        let target = root.appendingPathComponent("foreign").path
        try Data("owner-data".utf8).write(to: URL(fileURLWithPath: target))
        try FileManager.default.createSymbolicLink(atPath: lockPath, withDestinationPath: target)
        do { try server.start(); fatalError("symlink lock accepted") }
        catch let e as ControlFailure { precondition(e.exit == 4) }
        let unchanged = try String(contentsOfFile: target, encoding: .utf8)
        precondition(unchanged == "owner-data")
        print("Control socket tests passed")
    }
}

import Foundation
import Darwin

/// `cli status|install|remove` (#31): the `~/.local/bin/services-hub` link,
/// run here without the app. Only the helper inside Services Hub.app links
/// itself; a standalone copy can only report and remove.
func cliReply(_ request: ControlRequest) -> ControlEnvelope {
    // realpath(3), not resolvingSymlinksInPath (which drops a /private prefix):
    // run through ~/.local/bin, this is still the bundled helper.
    let invoked = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).path
    var executable = invoked
    if let resolved = realpath(invoked, nil) {
        executable = String(cString: resolved)
        free(resolved)
    }
    let link = CLILink(home: Paths.home, helperPath: CLILink.bundledHelper(executable: executable))
    let state: CLILink.State
    do {
        switch request.action {
        case "install": state = try link.install()
        case "remove": state = try link.remove()
        default: state = link.state()
        }
    } catch let failure as CLILink.Failure {
        let code: String
        switch failure.kind {
        case .foreign: code = "link_refused"
        case .noHelper: code = "no_bundled_helper"
        case .failed: code = "link_failed"
        }
        return .failure(request.command, ControlFailure(code: code, message: failure.message, exit: 5))
    } catch {
        return .failure(request.command, ControlFailure(code: "link_failed", message: "Could not change the link.", exit: 5))
    }
    let onPath = CLILink.isOnPath(link.binDirectory, path: ProcessInfo.processInfo.environment["PATH"])
    var result = link.report(state: state, onPath: onPath)
    if state == .installed && !onPath {
        result["humanStep"] = .string("Add ~/.local/bin to PATH, for example: echo 'export PATH=\"$HOME/.local/bin:$PATH\"' >> ~/.zprofile")
    }
    return .success(request.command, .object(result))
}

/// `secret <id> set <NAME> --yes`: the value comes from stdin only, never from
/// an argument, and is never printed. One line (a single trailing newline is
/// dropped), not empty, valid UTF-8, at most `secretValueLimit` bytes. Stdin
/// must be piped or redirected; a terminal is refused rather than prompted.
func secretValueFromStdin() throws -> String {
    let unusable = ControlFailure(code: "secret_input", message: "Pipe the secret value on stdin: one line, not empty, at most \(ControlRequest.secretValueLimit) bytes. Nothing was changed.", exit: 2)
    guard isatty(0) == 0 else { throw unusable }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 512)
    let deadline = DispatchTime.now().uptimeNanoseconds + 10_000_000_000
    while data.count <= ControlRequest.secretValueLimit + 2 {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < deadline else { throw unusable }
        var item = pollfd(fd: 0, events: Int16(POLLIN), revents: 0)
        let ready = poll(&item, 1, Int32(min((deadline - now) / 1_000_000 + 1, 1000)))
        if ready == 0 { continue }
        if ready < 0 { if errno == EINTR { continue }; throw unusable }
        let count = read(0, &buffer, buffer.count)
        if count < 0 { if errno == EINTR || errno == EAGAIN { continue }; throw unusable }
        if count == 0 { break }
        data.append(contentsOf: buffer.prefix(count))
    }
    if data.last == 10 { data.removeLast(); if data.last == 13 { data.removeLast() } }
    guard let value = String(data: data, encoding: .utf8), ControlRequest.safeSecretValue(value) else { throw unusable }
    return value
}

let arguments = Array(CommandLine.arguments.dropFirst())
let json = arguments.contains("--json") || arguments.first.map(ControlRequest.mutations.contains) == true
var command: String?
let reply: ControlEnvelope
do {
    var request = try ControlRequest.parse(arguments)
    command = request.command
    // `machine add` (#28 phase 3): the pairing token comes from stdin or a
    // file, after --yes was checked, and travels only over the private socket.
    if request.command == "machine" && request.action == "add" {
        request.token = try ControlRequest.readToken(arguments)
    }
    if request.command == "open" {
        do {
            reply = try ControlSocket.call(request, path: Paths.controlSocket)
        } catch let error as ControlFailure where error == .notRunning {
            // An explicit socket override is a scoped/offline request: never
            // fall through to launching a different instance or live profile.
            guard ProcessInfo.processInfo.environment["SERVICES_HUB_CONTROL_SOCKET"] == nil,
                  ProcessInfo.processInfo.environment["SERVICES_HUB_HOME_DIRECTORY"] == nil
            else { throw ControlFailure.notRunning }
            // Launch only THIS executable's containing app, never a bundle-id
            // lookup that could pick an old development/rollback copy.
            let executable = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
            let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            guard app.pathExtension == "app",
                  let bundle = Bundle(url: app), bundle.bundleIdentifier == "com.local.servicesapp"
            else { throw ControlFailure.notRunning }
            let launcher = Process()
            launcher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            launcher.arguments = [app.path]
            launcher.standardOutput = FileHandle.nullDevice
            launcher.standardError = FileHandle.nullDevice
            try launcher.run()
            launcher.waitUntilExit()
            guard launcher.terminationStatus == 0 else { throw ControlFailure.notRunning }
            reply = .success(request.command, .object(["opened": .bool(true)]))
        }
    } else if request.command == "cli" {
        reply = cliReply(request)
    } else {
        if let local = request.localReply() {
            reply = local   // includes the --yes refusal: stdin is not touched
        } else {
            if request.command == "secret", request.action == "set" { request.secretValue = try secretValueFromStdin() }
            reply = try ControlSocket.call(request, path: Paths.controlSocket)
        }
    }
} catch {
    reply = .failure(command, error as? ControlFailure ?? .malformed)
}
if json {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    // Every DTO field is JSON encodable. Still fail closed without raw diagnostics.
    do {
        let data = try encoder.encode(reply)
        FileHandle.standardOutput.write(data + Data([10]))
    } catch {
        print("{\"schema\":\"services-hub-cli/1\",\"command\":null,\"ok\":false,\"error\":{\"code\":\"encoding_failed\",\"message\":\"Cannot encode reply.\",\"exit\":1}}")
        exit(1)
    }
} else if let error = reply.error {
    FileHandle.standardError.write(Data("services-hub: \(error.message)\n".utf8))
} else {
    print(reply.result?.text ?? "Done.")
}
exit(reply.error?.exit ?? 0)

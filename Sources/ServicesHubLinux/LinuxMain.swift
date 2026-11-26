// Linux only (#40): on macOS this file compiles to nothing, so plain
// `swift build` / `swift test` there build just the shared core.
#if os(Linux)
import Foundation
import Dispatch
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// The `services-hub` executable's whole body (the SwiftPM `main.swift` only
/// calls this).
public enum ServicesHubLinuxMain {
    public static func run(_ arguments: [String]) -> Never {
        signal(SIGPIPE, SIG_IGN)
        let cli = LinuxCLI()
        let words = arguments.filter { $0 != "--json" }
        if words.first == "serve" && !(words.count == 2 && ["--help", "-h"].contains(words[1])) {
            serve(cli, Array(words.dropFirst()), json: arguments.contains("--json"))
        }
        let output = cli.execute(arguments)
        emit(output)
        exit(output.exit)
    }

    static func emit(_ output: LinuxCLI.Output) {
        if output.json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            if let data = try? encoder.encode(output.envelope) {
                FileHandle.standardOutput.write(data + Data([10]))
            } else {
                print("{\"schema\":\"services-hub-cli/1\",\"command\":null,\"ok\":false,\"error\":{\"code\":\"encoding_failed\",\"message\":\"Cannot encode reply.\",\"exit\":1}}")
                exit(1)
            }
        } else if let error = output.envelope.error {
            FileHandle.standardError.write(Data("services-hub: \(error.message)\n".utf8))
        } else {
            print(output.human ?? output.envelope.result?.text ?? "Done.")
            if let note = output.note { FileHandle.standardError.write(Data((note + "\n").utf8)) }
        }
    }

    /// Runs until stopped (SIGTERM/SIGINT). Exits 2 on bad options, 3 when an
    /// address cannot be listened on or a switched-on network has no address.
    static func serve(_ cli: LinuxCLI, _ args: [String], json: Bool) -> Never {
        func fail(_ failure: ControlFailure) -> Never {
            emit(LinuxCLI.Output(envelope: .failure("serve", failure), json: json))
            exit(failure.exit)
        }
        guard let options = LinuxCLI.parseServe(args) else { fail(.usage) }
        let addresses: [String]
        switch PeerServeAddresses.select(interfaces: PeerServeAddresses.active(), lan: options.lan,
                                         tailscale: options.tailscale, bind: options.bind) {
        case .success(let chosen): addresses = chosen
        case .failure(.notAllowed):
            fail(LinuxCLI.failure("bind_refused", "A --bind address is not this machine's, or its network (--lan/--tailscale) is off.", exit: 2))
        case .failure(.noAddress(let scope)):
            fail(LinuxCLI.failure("no_address", "No \(scope == .lan ? "local-network" : "Tailscale") address on this machine yet.", exit: 3))
        }
        // The dashboard check never asks serve's own port (it would only log a 401).
        let ownPort = OwnPort()
        var scanner = LinuxServiceScanner.live()
        scanner.pageProbe = { target, timeout in target.port != ownPort.value && WebPageProbe.servesPage(target, timeout: timeout) }
        let server = PeerScanServer(addresses: addresses, port: UInt16(options.port), clients: cli.clients,
                                    scanner: { scanner.scan() },
                                    log: { FileHandle.standardError.write(Data("services-hub serve: \($0)\n".utf8)) })
        do { try server.start() } catch {
            fail(LinuxCLI.failure("listen_failed", "Cannot listen on port \(options.port) (in use, or address not available).", exit: 3))
        }
        ownPort.value = Int(server.boundPort)
        let listening = addresses.map { $0.contains(":") ? "[\($0)]:\(server.boundPort)" : "\($0):\(server.boundPort)" }
        emit(LinuxCLI.Output(envelope: .success("serve", .object([
            "listening": .array(listening.map(ControlValue.string)), "port": .int(Int(server.boundPort)),
            "scans": .string("on_request"),
        ])), json: json, human: "services-hub serve: listening on \(listening.joined(separator: ", ")); scans only on request."))
        fflush(stdout)
        // Kept alive by the accept sources; there is no timer.
        withExtendedLifetime(server) { dispatchMain() }
    }

    /// Set once, after the listener is bound; read by scans on request.
    final class OwnPort: @unchecked Sendable {
        private let lock = NSLock()
        private var port = 0
        var value: Int {
            get { lock.lock(); defer { lock.unlock() }; return port }
            set { lock.lock(); port = newValue; lock.unlock() }
        }
    }
}
#endif

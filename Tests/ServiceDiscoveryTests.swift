import Foundation
import Darwin

private final class FakeRunner: DiscoveryCommandRunning {
    var calls: [(String, [String])] = []
    let outputs: [String: DiscoveryToolOutput]
    init(_ outputs: [String: DiscoveryToolOutput]) { self.outputs = outputs }
    func run(executable: String, arguments: [String], timeout: TimeInterval, maximumOutputBytes: Int) -> DiscoveryToolOutput {
        calls.append((executable, arguments))
        let key = executable == "/usr/sbin/lsof" ? "lsof-" + (arguments.contains("-iUDP") ? "udp" : "tcp") : executable
        return outputs[key] ?? DiscoveryToolOutput(stdout: "", succeeded: false)
    }
}

private struct FakeInspector: DiscoveryProcessInspecting {
    let paths: [Int32: String]
    let parents: [Int32: Int32]
    func executablePath(_ pid: Int32) -> String? { paths[pid] }
    func parentPID(_ pid: Int32) -> Int32? { parents[pid] }
}

@main
struct ServiceDiscoveryTests {
    static func main() {
        if CommandLine.arguments.contains("--runner-fixture") {
            signal(SIGTERM, SIG_IGN)
            usleep(2_000_000) // A child that keeps its stdout pipe open after TERM.
            return
        }
        // Construct a synthetic home path without embedding a concrete user path
        // in the public source. The scanner still receives the full path at runtime.
        let home = "/" + "Users/" + "example"
        let fake = FakeRunner([
            "/bin/launchctl": .init(stdout: "PID\tStatus\tLabel\n4321\t0\tai.hermes.gateway-demo\n-\t0\tcom.example.worker\n6000\t0\tapplication.com.example.visualizer.123.456\n8100\t0\tapplication.com.example.browser.1.2\n111\t0\tcom.apple.metadata\n2222\t0\thomebrew.mxcl.postgresql\n", succeeded: true),
            "lsof-tcp": .init(stdout: [
                "p5000", "cnode", "f20", "PTCP", "n127.0.0.1:5173",
                "p5001", "cpython3.12", "f3", "PTCP", "n*:8080", "f4", "PTCP", "n[::1]:8080",
                "p4400", "cpython3", "f7", "PTCP", "n127.0.0.1:8642",
                "p957", "crapportd", "f10", "PTCP", "n*:49152",
                "p6000", "cVisualizer", "f9", "PTCP", "n127.0.0.1:7777",
                "p7000", "ctoken=do-not-display", "f9", "PTCP", "n127.0.0.1:9999",
                "p5100", "cnode", "f8", "PTCP", "n127.0.0.2:3000",
                "p5101", "cnode", "f8", "PTCP", "n127.0.0.3:3000",
            ].joined(separator: "\n"), succeeded: true),
            "lsof-udp": .init(stdout: [
                "p957", "crapportd", "f11", "PUDP", "n*:5353",
                "p5000", "cnode", "f21", "PUDP", "n*:61234",
                "p6100", "cclient", "f5", "PUDP", "n127.0.0.1:5000->10.0.0.1:443",
            ].joined(separator: "\n"), succeeded: true),
        ])
        let inspector = FakeInspector(paths: [
            5000: "\(home)/.nvm/versions/node/v20/bin/node",
            4400: "\(home)/.hermes/venv/bin/python3",
            4321: "\(home)/.hermes/venv/bin/hermes",
            957: "/usr/libexec/rapportd",
            6000: "/Applications/Visualizer.app/Contents/MacOS/Visualizer",
            111: "/System/Library/Frameworks/CoreServices.framework/mds",
            5001: "/Applications/Xcode.app/Contents/Developer/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python",
        ], parents: [4400: 4321, 4321: 1, 5000: 1])
        let scanner = ServiceDiscoveryScanner(runner: fake, launchAgentNames: { ["com.example.agent.plist", "ai.hermes.gateway-demo.plist"] }, inspector: inspector)
        let results = scanner.scan()
        var failures: [String] = []
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) { if !condition() { failures.append(message) } }
        func row(_ key: String) -> DiscoveredService? { results.first { $0.id == key } }

        let started = ProcessInfo.processInfo.systemUptime
        let timedOut = BoundedDiscoveryCommandRunner().run(
            executable: CommandLine.arguments[0], arguments: ["--runner-fixture"],
            timeout: 0.1, maximumOutputBytes: 64)
        expect(!timedOut.succeeded, "a timed-out helper can never report success")
        expect(ProcessInfo.processInfo.systemUptime - started < 1,
               "TERM-resistant helper cannot hold discovery's pipe open indefinitely")

        // Ports are the primary result, with bind address, PID and process kept.
        let node = row("port-5173-127-0-0-1-node")
        expect(node?.endpoints == [DiscoveredEndpoint(proto: "tcp", address: "127.0.0.1", port: 5173)], "listener keeps its port and bind address")
        expect(node?.pid == 5000 && node?.process == "node" && node?.group == .web && node?.system == false, "user listener is a web server with its pid")
        let python = row("port-8080-python3-12")
        expect(python?.endpoints.count == 2 && python?.endpoints.map(\.address).sorted() == ["*", "::1"], "one row per process merges its sockets")
        expect(python?.endpoints.first?.label == "*:8080" && DiscoveredEndpoint(proto: "tcp", address: "::1", port: 8080).label == "[::1]:8080", "endpoint labels show the bind address")
        // #32: one program name on one port but two addresses is two programs.
        let twins = [row("port-3000-127-0-0-2-node"), row("port-3000-127-0-0-3-node")]
        expect(twins.map { $0?.pid } == [5100, 5101] && twins.allSatisfy { $0?.endpoints.count == 1 },
               "same name and port on two addresses: two rows, never merged")
        expect(python?.id == "port-8080-python3-12", "a wildcard listener keeps its port-only key")
        // A job's server child is attributed to the job through the parent chain.
        let hermes = row("job-ai-hermes-gateway-demo")
        expect(hermes?.launchdLabel == "ai.hermes.gateway-demo" && hermes?.ports == [8642], "launchd job owns its child's listener")
        expect(hermes?.group == .bots && hermes?.system == false && hermes?.classification == .observationOnly, "Hermes gateways are visible bots, observation-only")
        expect(results.filter { $0.launchdLabel == "ai.hermes.gateway-demo" }.count == 1, "an attributed job is not listed twice")
        expect(row("port-7777-127-0-0-1-visualizer")?.app == "Visualizer" && row("port-7777-127-0-0-1-visualizer")?.name == "Visualizer", "app bundle names are resolved")
        expect(row("port-7777-127-0-0-1-visualizer")?.launchdLabel == nil, "per-launch application.* labels never key or name a row")
        expect(!results.contains { $0.launchdLabel?.hasPrefix("application.") == true }, "GUI app instances are not listed as jobs")
        expect(python?.app == nil && python?.process == "python3.12", "interpreters inside another bundle are not named after it")
        expect(ServiceDiscoveryScanner.appName("/Applications/Xcode.app/Contents/Developer/usr/bin/python3") == nil, "tools inside a bundle are not the app")
        // Apple/system is flagged (the UI hides it by default), never dropped.
        let rapportd = results.first { $0.process == "rapportd" }
        expect(rapportd?.system == true && rapportd?.classification == .protectedSystem, "system listeners are flagged")
        expect(rapportd?.endpoints.contains(DiscoveredEndpoint(proto: "udp", address: "*", port: 5353)) == true, "non-ephemeral UDP ports are listed")
        expect(!results.contains { $0.endpoints.contains { $0.port == 61234 } }, "ephemeral UDP client sockets are dropped")
        expect(!results.contains { $0.process == "client" }, "connected UDP sockets are dropped")
        expect(row("job-com-apple-metadata")?.system == true, "Apple launchd jobs are system")
        expect(row("job-homebrew-mxcl-postgresql")?.name == "postgresql (Homebrew)", "Homebrew jobs read as their formula")
        expect(row("job-com-example-worker")?.source == "launchd job (not running)", "loaded but idle jobs are listed")
        expect(row("job-com-example-agent") != nil, "unloaded agent plists are listed by name only")
        // Ordering: the cap can never be spent on system rows first.
        if let firstSystem = results.firstIndex(where: \.system) {
            expect(!results[firstSystem...].contains { !$0.system }, "user rows sort before system rows")
        }
        expect(results.first?.group == .web, "web servers lead")
        // Privacy: process-derived strings are names, never paths, argv or secrets.
        for result in results {
            let strings = [result.name, result.process, result.app, result.launchdLabel].compactMap { $0 } + result.endpoints.map(\.address)
            expect(strings.allSatisfy { !$0.contains("/") && !$0.contains("Users") }, "no path fragments in \(result.id)")
            expect(strings.allSatisfy { !$0.lowercased().contains("token=") }, "secret-shaped labels are omitted")
            expect(result.id.range(of: "^[a-z][a-z0-9-]{0,31}$", options: .regularExpression) != nil, "key \(result.id) is a public token")
        }
        expect(!results.contains { $0.ports.contains(9999) }, "secret-shaped process names drop the row")
        expect(ServiceDiscoveryScanner.key("launchd", "com.example.a-very-long-label-that-keeps-going.worker").count <= 32, "long keys are bounded")
        expect(ServiceDiscoveryScanner.key("launchd", "com.example.a-very-long-label-that-keeps-going.worker")
               != ServiceDiscoveryScanner.key("launchd", "com.example.a-very-long-label-that-keeps-going.other"), "truncated keys stay distinct")
        expect(ServiceDiscoveryScanner.classification(for: "system-daemon") == .protectedSystem, "system-labelled entries are protected")
        // Fixed read-only argv only: lsof for TCP/UDP and launchctl list.
        expect(fake.calls.allSatisfy { !$0.1.contains("sudo") && !$0.1.contains("start") && !$0.1.contains("stop") && !$0.1.contains("kickstart") }, "scanner uses fixed read-only argv")
        expect(fake.calls.contains { $0.0 == "/usr/sbin/lsof" && $0.1 == ["-nP", "+c", "0", "-iTCP", "-sTCP:LISTEN", "-FpcPn"] }, "TCP listener scan uses fixed argv")
        expect(fake.calls.contains { $0.0 == "/bin/launchctl" && $0.1 == ["list"] }, "launchctl is only listed")
        expect(!fake.calls.contains { $0.0 == "/bin/ps" || $0.0.hasSuffix("/brew") }, "no generic process list or Homebrew call")

        let request = DashboardDiscoveryRequest(schemaVersion: 1, product: "services-hub", request: "scan")
        let requestData = try! JSONEncoder().encode(request)
        let requestEnvelope = try! JSONSerialization.jsonObject(with: requestData) as! [String: Any]
        expect(requestEnvelope.count == 3 && requestEnvelope["schemaVersion"] as? Int == 1 && requestEnvelope["product"] as? String == "services-hub" && requestEnvelope["request"] as? String == "scan", "bridge request uses the exact versioned envelope")
        let response = DashboardDiscoveryResponse(schemaVersion: 1, product: "services-hub", results: results, error: nil)
        let decoded = try? JSONDecoder().decode(DashboardDiscoveryResponse.self, from: JSONEncoder().encode(response))
        expect(decoded?.results == results, "bridge response round-trips with ports and attribution")
        let legacy = #"{"schemaVersion":1,"product":"services-hub","error":null,"results":[{"id":"x","name":"x","source":"s","classification":"observation_only","reason":"r"}]}"#
        expect((try? JSONDecoder().decode(DashboardDiscoveryResponse.self, from: Data(legacy.utf8)))?.results.first?.group == .other, "v1 payloads without the additive fields still decode")
        let many = Array(repeating: results[0], count: 2_000)
        let fitted = DashboardDiscoveryResponse.fitted(many)
        expect(!fitted.isEmpty && (try! JSONEncoder().encode(fitted)).count <= 120 * 1024, "bridge output is trimmed to the response cap")
        if failures.isEmpty { print("ServiceDiscoveryTests: PASS") } else { failures.forEach { fputs("FAIL: \($0)\n", stderr) }; exit(1) }
    }
}

import Foundation

// Pure address/form checks only: never open a browser or touch live manifests.
@main
struct ServiceBrowserTests {
    static var checks = 0
    static var failures: [String] = []
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        if !condition() { failures.append(message) }
    }

    static func main() throws {
        let source = Data(#"{"id":"browser-fixture","name":"Browser fixture","command":"/usr/bin/true","open_url":"HTTPS://example.com:8443/dashboard?q=%2F#status","healthcheck":{"type":"tcp","port":8000}}"#.utf8)
        let manifest = try JSONDecoder().decode(ServiceManifest.self, from: source)
        let encoded = try JSONEncoder().encode(manifest)
        let json = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        expect(json["open_url"] as? String == "HTTPS://example.com:8443/dashboard?q=%2F#status",
               "optional open_url must decode and encode without changing its exact string")

        let generation = ManifestGeneration(id: manifest.id, sourcePath: "/unused/browser-fixture.json", contentHash: "fixture", filesystemIdentity: "fixture")
        let edit = ServiceFormModel(editing: manifest, generation: generation)
        edit.name = "Renamed fixture"
        expect(edit.isValid, "existing manifest with open_url remains editable")
        expect(edit.build().openURL == manifest.openURL, "unrelated form edit preserves exact open_url")
        expect(ServiceFormModel(duplicating: manifest).build().openURL == manifest.openURL, "duplicate preserves exact open_url")

        for invalid in ["file:///tmp/dashboard.html", "javascript:alert(1)", "ftp://example.com/", "http:///dashboard", " https://example.com/ "] {
            edit.openURL = invalid
            expect(!edit.isValid && edit.validationError?.contains("Address to open") == true,
                   "form rejects invalid address with a clear field error")
        }
        edit.openURL = "https://example.com/app?q=%2f#top"
        expect(edit.isValid && edit.build().openURL == edit.openURL, "valid changed override is preserved exactly")
        edit.openURL = ""
        expect(edit.isValid && edit.build().openURL == nil, "clearing override restores automatic address")
        let editedJSON = try JSONEncoder().encode(edit.build())
        let editedObject = try JSONSerialization.jsonObject(with: editedJSON) as! [String: Any]
        expect(editedObject["open_url"] == nil, "unset open_url is omitted on disk")

        expect(manifest.browserURL?.absoluteString == "HTTPS://example.com:8443/dashboard?q=%2F#status", "override wins over the TCP default")
        let http = ServiceManifest(id: "http", name: "HTTP", command: "/usr/bin/true",
                                   healthcheck: HealthCheck(type: .http, url: "https://example.com:8443/health/live?token=ignored#fragment"))
        expect(http.defaultBrowserURL?.absoluteString == "https://example.com:8443/", "HTTP default is its origin plus slash")
        let tcp = ServiceManifest(id: "tcp", name: "TCP", command: "/usr/bin/true",
                                  healthcheck: HealthCheck(type: .tcp, host: "0.0.0.0", port: 5432))
        expect(tcp.browserURL?.absoluteString == "http://127.0.0.1:5432/", "every TCP port is offered, including non-web ports")
        let daemon = ServiceManifest(id: "daemon", name: "Daemon", command: "/usr/bin/true",
                                     healthcheck: HealthCheck(type: .pgrep, patterns: ["daemon"]))
        expect(daemon.browserURL == nil, "portless services without a web URL have no action")
        expect(ServiceBrowserAddress.defaultURL(healthURL: nil, tcpPorts: [9000, 3000, 8000])?.absoluteString == "http://127.0.0.1:3000/", "lowest of multiple TCP ports wins")
        for healthURL in ["http://0.0.0.0:8000/health", "http://[::]:8000/health"] {
            expect(ServiceBrowserAddress.defaultURL(healthURL: healthURL)?.absoluteString == "http://127.0.0.1:8000/", "wildcard HTTP bind maps to loopback")
        }
        expect(ServiceBrowserAddress.defaultURL(healthURL: "http://user:password@example.com/health?q=x#y")?.absoluteString == "http://example.com/", "health origin drops credentials, path, query and fragment")
        expect(ServiceBrowserAddress.defaultURL(healthURL: "ftp://example.com/health") == nil, "non-HTTP health URL is not opened")
        expect(ServiceBrowserAddress.defaultURL(healthURL: "ftp://example.com/health", tcpPorts: [8000])?.absoluteString == "http://127.0.0.1:8000/", "non-web health URL falls back to TCP")

        // #32: an automatic TCP address is the watched host; wildcard, missing host and localhost are the IPv4 loopback.
        for (host, expected) in [("127.0.0.1", "http://127.0.0.1:8080/"), ("127.0.0.2", "http://127.0.0.2:8080/"),
                                 ("::1", "http://[::1]:8080/"), ("0:0:0:0:0:0:0:1", "http://[::1]:8080/"), ("[::1]", "http://[::1]:8080/"),
                                 ("FE80::A", "http://[fe80::a]:8080/"), ("192.168.1.5", "http://192.168.1.5:8080/"),
                                 ("0.0.0.0", "http://127.0.0.1:8080/"), ("*", "http://127.0.0.1:8080/"), ("::", "http://127.0.0.1:8080/"),
                                 ("0:0:0:0:0:0:0:0", "http://127.0.0.1:8080/"), ("localhost", "http://127.0.0.1:8080/"),
                                 ("Example.COM", "http://example.com:8080/")] {
            let m = ServiceManifest(id: "tcp-host", name: "TCP host", command: "/usr/bin/true",
                                    healthcheck: HealthCheck(type: .tcp, host: host, port: 8080))
            expect(m.browserURL?.absoluteString == expected, "tcp host \(host) opens \(expected)")
        }
        let noHost = ServiceManifest(id: "tcp-nohost", name: "TCP no host", command: "/usr/bin/true", healthcheck: HealthCheck(type: .tcp, port: 8080))
        expect(noHost.browserURL?.absoluteString == "http://127.0.0.1:8080/", "tcp without a host opens the IPv4 loopback")
        for bad in ["bad host", "a/b", "evil.com/@x", "fe80::1%en0", ""] {
            let m = ServiceManifest(id: "tcp-bad", name: "TCP bad", command: "/usr/bin/true", healthcheck: HealthCheck(type: .tcp, host: bad, port: 8080))
            expect(m.browserURL == nil, "tcp host '\(bad)' cannot become an address")
        }
        let pinned = ServiceManifest(id: "tcp-pinned", name: "TCP pinned", openURL: "https://example.com/app", command: "/usr/bin/true",
                                     healthcheck: HealthCheck(type: .tcp, host: "127.0.0.2", port: 8080))
        expect(pinned.browserURL?.absoluteString == "https://example.com/app", "an authored open_url beats the watched TCP host")
        expect(ServiceBrowserAddress.defaultURL(healthURL: "http://[0:0:0:0:0:0:0:0]:8000/health")?.absoluteString == "http://127.0.0.1:8000/",
               "an expanded IPv6 wildcard health host maps to loopback")
        expect(ServiceBrowserAddress.defaultURL(healthURL: "http://127.0.0.2:8000/health", tcpHost: "127.0.0.9", tcpPorts: [1])?.absoluteString == "http://127.0.0.2:8000/",
               "a health URL still wins over the TCP host")

        for invalid in ["file:///tmp/dashboard.html", "javascript:alert(1)", "ftp://example.com/", "example.com", "http:///dashboard", "", "https://example.com:99999/"] {
            let fixture: [String: Any] = ["id": "invalid-browser", "name": "Invalid browser", "command": "/usr/bin/true",
                                          "open_url": invalid, "healthcheck": ["type": "tcp", "port": 8000]]
            do {
                _ = try JSONDecoder().decode(ServiceManifest.self, from: JSONSerialization.data(withJSONObject: fixture))
                expect(false, "invalid open_url rejected: \(invalid)")
            } catch {
                expect(error.localizedDescription.contains("open_url"), "invalid override error names open_url")
            }
        }

        if failures.isEmpty { print("ServiceBrowserTests: PASS (\(checks) checks)") }
        else { failures.forEach { fputs("FAIL: \($0)\n", stderr) }; exit(1) }
    }
}

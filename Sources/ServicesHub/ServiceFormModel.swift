import Foundation
import SwiftUI

/// Draft state + validation for the Add / Edit Service form. Maps 1:1 to
/// `ServiceManifest`. CRITICAL SAFETY: `command` is an explicit executable path +
/// args[], never a shell string — the form refuses `sh -c …` style input.
final class ServiceFormModel: ObservableObject {
    // Identity
    @Published var name = ""
    @Published var id = ""
    @Published var category = ""
    @Published var openURL = ""

    // Command
    @Published var command = ""
    @Published var argsText = ""        // one argument per line
    @Published var cwd = ""
    @Published var envText = ""         // KEY=VALUE, one per line
    /// Write-only secret entry: NAME=value lines stored in the Keychain on save,
    /// NAME= (empty value) removes one. Never populated from stored secrets (we
    /// don't read values back); `storedSecretNames` shows what already exists.
    @Published var secretsText = ""
    @Published var storedSecretNames: [String] = []
    /// Present when editing a launchd-backed manifest; carried through save so
    /// the form can never silently strip the launchd binding (there is no exec
    /// command to validate in that case).
    var launchdJob: LaunchdJob?
    /// Same carry-through for switch manifests (write a state file, own no process).
    var switchControl: SwitchControl?
    /// Same carry-through for read-only monitored items (no control channel).
    var observe: ObserveOnly?
    /// True for launchd/switch/observe items: there is no exec command to edit.
    var hasNoCommand: Bool { launchdJob != nil || switchControl != nil || observe != nil }

    // Lifecycle — who owns this service. Supervised exposes autostart + respawn;
    // cooperative services are observed only (one-shot requests, no enforcement).
    @Published var mode: ServiceMode = .supervised
    @Published var autostart = false
    @Published var restart = "on-failure"   // no | on-failure | always

    // Health check
    @Published var healthType: HealthCheck.Kind = .tcp
    @Published var host = "127.0.0.1"
    @Published var portText = ""
    @Published var url = ""
    @Published var expectStatusText = "200"
    @Published var patternsText = ""    // one per line
    @Published var requireAll = true
    @Published var pidfilePath = ""
    /// A `hermes-profile` check's profile (#27). The check is offered only
    /// when the opened manifest already has one (`offersHermesProfile`).
    @Published var hermesProfile = ""
    private(set) var offersHermesProfile = false

    // Keep the imported representation for every field the user leaves alone.
    // The line editors cannot represent argv/env values containing newlines.
    private var original: ServiceManifest?
    private var initialFields: [String: String] = [:]
    private var fields: [String: String] {
        ["name": name, "id": id, "category": category, "openURL": openURL, "command": command,
         "args": argsText, "cwd": cwd, "env": envText, "mode": mode.rawValue,
         "restart": restart, "host": host, "port": portText, "url": url,
         "status": expectStatusText, "patterns": patternsText,
         "all": String(requireAll), "path": pidfilePath, "profile": hermesProfile]
    }
    private func unchanged(_ key: String) -> Bool { initialFields[key] == fields[key] }

    let isEditing: Bool
    /// Exact immutable filesystem generation the form opened. Every destructive edit
    /// must retain this authority rather than re-reading whatever later occupies path.
    let originalGeneration: ManifestGeneration?

    /// True once the user edits the identifier by hand (or it's pre-set by an
    /// edit/duplicate/template), which freezes name→id auto-derivation. Set ONLY via
    /// the id field's binding (a user edit), never by our own programmatic writes.
    @Published var idEditedByUser = false

    static let restartOptions = ["no", "on-failure", "always"]

    init() {
        isEditing = false
        originalGeneration = nil
    }

    init(editing m: ServiceManifest, generation: ManifestGeneration) {
        isEditing = true
        originalGeneration = generation
        populate(from: m)
        idEditedByUser = true   // a real service's id is stable; don't auto-rewrite
    }

    init(duplicating m: ServiceManifest) {
        isEditing = false
        originalGeneration = nil
        populate(from: m)
        name = String(localized: "\(m.name) copy")
        id = "\(m.id)-copy"
        idEditedByUser = true
    }

    private func populate(from m: ServiceManifest) {
        name = m.name
        id = m.id
        category = m.category ?? ""
        openURL = m.openURL ?? ""
        launchdJob = m.launchd
        switchControl = m.switchControl
        observe = m.observe
        command = m.command
        argsText = m.args.joined(separator: "\n")
        cwd = m.cwd ?? ""
        envText = m.env.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "\n")
        storedSecretNames = m.secretEnv.sorted()
        mode = m.resolvedMode
        autostart = m.autostart
        restart = m.restart ?? "on-failure"

        let hc = m.healthcheck
        healthType = hc.type
        host = hc.host ?? "127.0.0.1"
        portText = hc.port.map(String.init) ?? ""
        url = hc.url ?? ""
        expectStatusText = (hc.expectStatus ?? 200).description
        patternsText = (hc.patterns ?? []).joined(separator: "\n")
        requireAll = hc.requireAll ?? true
        pidfilePath = hc.path ?? ""
        hermesProfile = hc.profile ?? ""
        offersHermesProfile = hc.type == .hermesProfile
        original = m
        initialFields = fields
    }

    // MARK: - Id auto-derivation

    func nameChanged() {
        guard !idEditedByUser else { return }
        id = Self.slugifyToId(name)   // programmatic write — does not set idEditedByUser
    }

    /// Invoked from the id field's binding on a USER edit (programmatic `id =`
    /// writes don't route through here), so it reliably freezes auto-derivation.
    func idEditedManually(_ newValue: String) {
        id = newValue
        idEditedByUser = true
    }

    static func slugifyToId(_ name: String) -> String {
        var s = String(name.lowercased().map { ($0.isLetter || $0.isNumber) ? $0 : "-" })
        while s.contains("--") { s = s.replacingOccurrences(of: "--", with: "-") }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return s.isEmpty ? "" : "com.example.\(s)"
    }

    // MARK: - Parsed list fields

    var args: [String] {
        if let original, unchanged("args") { return original.args }
        return argsText.isEmpty ? [] : argsText.components(separatedBy: "\n")
    }

    var env: [String: String] {
        if let original, unchanged("env") { return original.env }
        var out: [String: String] = [:]
        for raw in envText.split(separator: "\n") {
            let t = raw.trimmingCharacters(in: .whitespaces)
            guard let eq = t.firstIndex(of: "=") else { continue }
            let k = String(t[..<eq]).trimmingCharacters(in: .whitespaces)
            let v = String(t[t.index(after: eq)...])
            if !k.isEmpty { out[k] = v }
        }
        return out
    }

    var patterns: [String] {
        if let original, unchanged("patterns") { return original.healthcheck.patterns ?? [] }
        return patternsText.split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Secret lines the user just entered. `NAME=value` adds/updates; `NAME=`
    /// (empty value) marks removal. The Keychain writes happen at save time.
    var secretEntries: [(name: String, value: String)] {
        var out: [(String, String)] = []
        for raw in secretsText.split(separator: "\n") {
            let t = raw.trimmingCharacters(in: .whitespaces)
            guard let eq = t.firstIndex(of: "=") else { continue }
            let k = String(t[..<eq]).trimmingCharacters(in: .whitespaces)
            let v = String(t[t.index(after: eq)...])
            if !k.isEmpty { out.append((k, v)) }
        }
        return out
    }

    /// Final env-var names that will be Keychain-backed for this manifest: the ones
    /// already stored, plus newly-entered names, minus any explicitly removed.
    var secretNames: [String] {
        var names = Set(storedSecretNames)
        for (n, v) in secretEntries {
            if v.isEmpty { names.remove(n) } else { names.insert(n) }
        }
        return names.sorted()
    }

    var commandPreview: String {
        if observe != nil { return String(localized: "nothing — read-only monitoring, no control channel") }
        if let sw = switchControl { return String(localized: "switch — writes \(sw.stateFile); owns no process") }
        if let job = launchdJob { return String(localized: "launchd job \(job.label) — start/stop via launchctl") }
        return ([command.trimmingCharacters(in: .whitespaces)] + args)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    // MARK: - Validation

    var openURLValidationError: String? {
        guard !openURL.isEmpty, ServiceBrowserAddress.webURL(openURL) == nil else { return nil }
        return String(localized: "Address to open must be an http(s) URL with a host, e.g. http://127.0.0.1:8000/.")
    }

    /// nil when the draft is valid; otherwise a human message for the footer.
    var validationError: String? {
        if let error = openURLValidationError { return error }
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        if trimmedName.isEmpty { return String(localized: "Name is required.") }

        let trimmedId = id.trimmingCharacters(in: .whitespaces)
        if trimmedId.isEmpty { return String(localized: "Identifier is required.") }
        if trimmedId.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) == nil {
            return String(localized: "Identifier may only contain letters, numbers, dot, dash and underscore.")
        }

        // launchd/switch/observe items have no exec command — nothing to validate here.
        if !hasNoCommand {
            let cmd = command.trimmingCharacters(in: .whitespaces)
            if cmd.isEmpty { return String(localized: "Executable path is required.") }
            if CommandSafety.isShellCommandString(command: cmd, args: args) {
                return String(localized: "Shell command strings aren’t allowed. Point the executable at a real program and pass arguments separately — no “sh -c …”.")
            }
            let expanded = (cmd as NSString).expandingTildeInPath
            if !FileManager.default.isExecutableFile(atPath: expanded) {
                return String(localized: "No executable found at \(expanded).")
            }
        }

        switch healthType {
        case .tcp:
            guard let p = Int(portText.trimmingCharacters(in: .whitespaces)), (1...65535).contains(p) else {
                return String(localized: "Enter a port between 1 and 65535.")
            }
        case .http:
            let u = url.trimmingCharacters(in: .whitespaces)
            guard let c = URLComponents(string: u),
                  c.scheme == "http" || c.scheme == "https",
                  let h = c.host, !h.isEmpty
            else { return String(localized: "Enter an http(s) URL with a host, e.g. http://127.0.0.1:8000/health.") }
            if Int(expectStatusText.trimmingCharacters(in: .whitespaces)) == nil {
                return String(localized: "Expected status must be a number.")
            }
        case .pgrep:
            if patterns.isEmpty { return String(localized: "Add at least one process-match pattern.") }
        case .pidfile:
            if pidfilePath.trimmingCharacters(in: .whitespaces).isEmpty { return String(localized: "Enter the PID file path.") }
        case .launchd:
            if launchdJob == nil { return String(localized: "A launchd check needs a launchd job.") }
        case .hermesProfile:
            if !HermesProfileCheck.isValidProfile(hermesProfile.trimmingCharacters(in: .whitespaces)) {
                return String(localized: "Enter a Hermes profile name (a-z, 0-9, _ and -).")
            }
        }
        return nil
    }

    var isValid: Bool { validationError == nil }

    // MARK: - Build

    func build() -> ServiceManifest {
        let trimmedHost = host.trimmingCharacters(in: .whitespaces)
        var hc: HealthCheck
        switch healthType {
        case .tcp:
            hc = HealthCheck(
                type: .tcp,
                host: trimmedHost.isEmpty ? "127.0.0.1" : trimmedHost,
                port: Int(portText.trimmingCharacters(in: .whitespaces)),
                intervalSeconds: 5, timeoutSeconds: 2, startPeriodSeconds: 10
            )
        case .http:
            hc = HealthCheck(
                type: .http,
                url: url.trimmingCharacters(in: .whitespaces),
                expectStatus: Int(expectStatusText.trimmingCharacters(in: .whitespaces)) ?? 200,
                intervalSeconds: 5, timeoutSeconds: 2, startPeriodSeconds: 10
            )
        case .pgrep:
            hc = HealthCheck(type: .pgrep, patterns: patterns, requireAll: requireAll)
        case .pidfile:
            hc = HealthCheck(type: .pidfile, path: pidfilePath.trimmingCharacters(in: .whitespaces))
        case .launchd:
            hc = HealthCheck(type: .launchd)
        case .hermesProfile:
            hc = HealthCheck(type: .hermesProfile, profile: hermesProfile.trimmingCharacters(in: .whitespaces))
        }

        if let old = original?.healthcheck {
            hc.intervalSeconds = old.intervalSeconds
            hc.timeoutSeconds = old.timeoutSeconds
            hc.startPeriodSeconds = old.startPeriodSeconds
            hc.match = old.match
            if healthType == old.type {
                if unchanged("host") { hc.host = old.host }
                if unchanged("port") { hc.port = old.port }
                if unchanged("url") { hc.url = old.url }
                if unchanged("status") { hc.expectStatus = old.expectStatus }
                if unchanged("patterns") { hc.patterns = old.patterns }
                if unchanged("all") { hc.requireAll = old.requireAll }
                if unchanged("path") { hc.path = old.path }
                if unchanged("profile") { hc.profile = old.profile }
                // The editor has no hermes_home field: it stays as written.
                hc.hermesHome = old.hermesHome
            }
        }

        let fallback: String?
        switch healthType {
        case .tcp, .http: fallback = "port"
        case .pgrep: fallback = "pgrep"
        case .pidfile, .launchd, .hermesProfile: fallback = nil
        }
        // Items with no exec command have nothing to signal: no stop spec.
        let stop = hasNoCommand ? nil : StopSpec(strategy: "sigterm", timeoutSeconds: 10, fallback: fallback)

        let trimmedCategory = category.trimmingCharacters(in: .whitespaces)
        let trimmedCwd = cwd.trimmingCharacters(in: .whitespaces)
        // A name that's Keychain-backed must never also appear as plaintext env in
        // the file — the secret wins and stays out of the manifest entirely.
        let secretNameSet = Set(secretNames)
        let plaintextEnv = env.filter { !secretNameSet.contains($0.key) }
        var result = ServiceManifest(
            id: unchanged("id") ? original!.id : id.trimmingCharacters(in: .whitespaces),
            name: unchanged("name") ? original!.name : (name.trimmingCharacters(in: .whitespaces)),
            category: unchanged("category") ? original!.category : (trimmedCategory.isEmpty ? nil : trimmedCategory),
            openURL: unchanged("openURL") ? original!.openURL : (openURL.isEmpty ? nil : openURL),
            cwd: unchanged("cwd") ? original!.cwd : (trimmedCwd.isEmpty ? nil : trimmedCwd),
            command: unchanged("command") ? original!.command : (command.trimmingCharacters(in: .whitespaces)),
            args: args,
            env: plaintextEnv,
            secretEnv: secretNames,
            launchd: launchdJob,
            switchControl: switchControl,
            observe: observe,
            mode: unchanged("mode") ? original!.mode : (observe == nil ? mode : .cooperative),
            // Lifecycle fields only mean something when Services Hub owns the
            // service; a cooperative manifest stays bare so external tools reading
            // it can't misread an intent that isn't enforced.
            autostart: mode == .supervised ? autostart : false,
            restart: unchanged("restart") && unchanged("mode") ? original!.restart : (mode == .supervised ? restart : nil),
            stop: original != nil ? original!.stop : stop,
            healthcheck: hc
        )
        if let original {
            result.schemaVersion = original.schemaVersion
            if autostart == original.autostart { result.autostart = original.autostart }
        }
        return result
    }

    // MARK: - Templates

    enum Template: String, CaseIterable, Identifiable {
        case webServer, telegramBot, custom
        var id: String { rawValue }
        var title: String {
            switch self {
            case .webServer: return String(localized: "Web Server / API")
            case .telegramBot: return String(localized: "Telegram Bot")
            case .custom: return String(localized: "Custom Command")
            }
        }
        var systemImage: String {
            switch self {
            case .webServer: return "server.rack"
            case .telegramBot: return "paperplane.fill"
            case .custom: return "terminal.fill"
            }
        }
        var blurb: String {
            switch self {
            case .webServer: return String(localized: "A program that listens on a port")
            case .telegramBot: return String(localized: "A long-running bot process")
            case .custom: return String(localized: "Any command or daemon")
            }
        }
    }

    /// Populate this draft from a starter template (placeholder, non-personal paths).
    func apply(_ template: Template) {
        switch template {
        case .webServer:
            name = String(localized: "My Web Server")
            id = "com.example.my-web-server"
            category = "Servers"
            command = "/opt/homebrew/bin/python3"
            argsText = "-m\nhttp.server\n8000"
            cwd = "~/path/to/project"
            envText = ""
            secretsText = ""
            healthType = .tcp
            host = "127.0.0.1"
            portText = "8000"
            mode = .supervised
            restart = "on-failure"
        case .telegramBot:
            name = String(localized: "My Telegram Bot")
            id = "com.example.my-telegram-bot"
            category = "Telegram Bots"
            command = "~/path/to/bot/.venv/bin/python3"
            argsText = "main.py"
            cwd = "~/path/to/bot"
            envText = ""
            // Token goes to the Keychain, not the manifest file.
            secretsText = "BOT_TOKEN=replace-with-your-token"
            healthType = .pgrep
            patternsText = "main.py"
            requireAll = true
            mode = .supervised
            restart = "always"
        case .custom:
            name = String(localized: "My Service")
            id = "com.example.my-service"
            category = ""
            command = "/usr/bin/true"
            argsText = ""
            cwd = ""
            envText = ""
            secretsText = ""
            healthType = .pidfile
            pidfilePath = "/tmp/my-service.pid"
            mode = .supervised
            restart = "on-failure"
        }
        // Freeze id auto-derivation: the template set an explicit id.
        idEditedByUser = true
    }
}

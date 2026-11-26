import Foundation

/// Wire DTOs only; lifecycle authority is enforced by the app, never the client.
indirect enum ControlValue: Codable, Equatable {
    case object([String: ControlValue]), array([ControlValue]), string(String), bool(Bool), int(Int), null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int.self) { self = .int(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([ControlValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: ControlValue].self)) }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    var text: String {
        switch self {
        case .object(let v): return v.keys.sorted().map { "\($0): \(v[$0]!.text)" }.joined(separator: "\n")
        case .array(let v): return v.isEmpty ? "(none)" : v.map(\.text).joined(separator: "\n\n")
        case .string(let v): return v
        case .bool(let v): return v ? "yes" : "no"
        case .int(let v): return String(v)
        case .null: return "unavailable"
        }
    }
}

struct ControlFailure: Error, Codable, Equatable {
    let code: String
    let message: String
    let exit: Int32
    static let usage = Self(code: "usage", message: "Invalid command or arguments. Run services-hub --help.", exit: 2)
    static let notRunning = Self(code: "not_running", message: "Services Hub is not running. Open Services Hub, then retry.", exit: 3)
    static let refused = Self(code: "socket_refused", message: "Private control socket ownership, permissions or peer could not be verified.", exit: 4)
    static let timeout = Self(code: "timeout", message: "Services Hub did not answer before the deadline. Retry later.", exit: 3)
    static let malformed = Self(code: "invalid_protocol", message: "Invalid control protocol message.", exit: 1)
    static let tooLarge = Self(code: "message_too_large", message: "Control message exceeds the size limit.", exit: 1)
    /// A command that hands over a pairing token (#31): refused without --yes.
    static let confirmationRequired = Self(code: "confirmation_required",
                                           message: "This shares a secret: check with the user first. Add --yes once they agreed.", exit: 4)
    static let invalidToken = Self(code: "invalid_token",
                                   message: "No well-formed pairing token on stdin or in the file (shp_ + 64 hex).", exit: 2)
}

struct ControlEnvelope: Codable {
    let schema: String
    let command: String?
    let ok: Bool
    let result: ControlValue?
    let error: ControlFailure?
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schema, forKey: .schema)
        try c.encode(command, forKey: .command)
        try c.encode(ok, forKey: .ok)
        try c.encodeIfPresent(result, forKey: .result)
        try c.encodeIfPresent(error, forKey: .error)
    }
    static func success(_ command: String, _ result: ControlValue) -> Self {
        Self(schema: "services-hub-cli/1", command: command, ok: true, result: result, error: nil)
    }
    static func failure(_ command: String?, _ error: ControlFailure) -> Self {
        Self(schema: "services-hub-cli/1", command: command, ok: false, result: nil, error: error)
    }
    func validated(for request: ControlRequest) throws -> Self {
        guard schema == "services-hub-cli/1", command == request.command,
              ok ? (result != nil && error == nil) : (result == nil && error != nil && (1...6).contains(error!.exit))
        else { throw ControlFailure.malformed }
        return self
    }
}

struct ControlRequest: Codable {
    let schema: String
    let command: String
    let id: String?
    var path: String? = nil
    var allowControl: Bool? = nil
    var confirm: Bool? = nil
    /// `add --scan <key>`: a scan result's stable key.
    var key: String? = nil
    /// `rename <target> <name>`; nil with `clear` for `--clear`.
    var name: String? = nil
    var clear: Bool? = nil
    /// `scan` filters, canonical order: --all, --hidden, --system.
    var options: [String]? = nil
    /// `settings <setting> <value>`; both nil for plain `settings`.
    /// `mode <value>`: `value` only; nil for plain `mode`.
    var setting: String? = nil
    var value: String? = nil
    /// `cli status|install|remove` (offline; never sent to the app);
    /// `secret <id> set|remove <NAME>`; `folder <action> <folder> [<new name in name>]`;
    /// `machine add|remove|list` (#28 phase 3): the verb.
    var action: String? = nil
    /// `folder` / `move <id> <folder|auto>`.
    var folder: String? = nil
    /// `machine add`: the address, port and the token the CLI read from stdin
    /// or a file (never from argv). `name` is the machine's name; `id` the one
    /// to remove.
    var address: String? = nil
    var port: Int? = nil
    var token: String? = nil
    /// `secret <id> set|remove <NAME>` (the action is `set` or `remove`): the
    /// env-var name, public metadata. The value never appears in argv.
    var secretName: String? = nil
    /// `secret <id> set <NAME>`: the value, read from stdin by the CLI and sent
    /// once over the private socket. Never echoed, logged or part of a reply.
    var secretValue: String? = nil
    static let mutations = ["add", "import", "edit", "remove", "trust", "untrust", "control", "start", "stop", "hide", "unhide",
                            "rename", "favorite", "unfavorite", "settings", "secret", "mode", "pick", "unpick", "folder", "move",
                            "machine"]
    static let defaultMachinePort = 7788
    static let commands = ["open", "status", "list", "show", "scan", "refresh", "doctor", "quit", "cli", "version", "commands", "help"]
        + mutations
    static let offline = ["cli", "version", "commands", "help"]
    /// Commands that grant or withdraw control, or store or remove a secret,
    /// and so need `--yes` (#31). `control <id> on` needs it too (it grants
    /// control; `control <id> off` does not), see `lacksYes`. (`machine add`
    /// has its own `--yes`.)
    static let needsYes = ["trust", "untrust", "secret"]
    /// True when this request needs `--yes` (#31) and does not carry it:
    /// `trust`, `untrust`, `secret` and `control <id> on`.
    var lacksYes: Bool {
        (Self.needsYes.contains(command) || (command == "control" && allowControl == true)) && confirm != true
    }
    static let scanOptions = ["--all", "--hidden", "--system"]
    static let cliActions = ["status", "install", "remove"]
    static let secretActions = ["set", "remove"]
    /// A secret's value: one line of at most this many UTF-8 bytes (a request is limited to 8 KiB on the wire).
    static let secretValueLimit = 2048
    /// `AutoRefresh` raw values (the CLI does not link the app's types).
    static let autoRefreshValues = ["off", "5m", "15m", "1h", "6h"]
    /// Every switch and picker of the app's Settings (#31), as `settings
    /// <setting> <value>` spells it. The app applies each one through the
    /// same state its own control uses (`ServicesAppState.applySetting`).
    static let settingValues: [(name: String, values: [String])] = [
        ("auto-refresh", autoRefreshValues),
        ("theme", ["retro", "standard"]),
        ("accent", ["app", "system"]),
        ("crt-sweep", ["on", "off"]),
        ("menu-bar-icon-colour", ["on", "off"]),
        ("show-in-dock", ["on", "off"]),
        ("show-in-menu-bar", ["on", "off"]),
        ("show-system", ["on", "off"]),
        ("launch-at-login", ["on", "off"]),
    ]
    static func settingAllows(_ name: String, _ value: String) -> Bool {
        settingValues.contains { $0.name == name && $0.values.contains(value) }
    }
    /// `auto-refresh` → `autoRefresh`: the key `settings` reports a value under.
    static func settingKey(_ name: String) -> String {
        let words = name.split(separator: "-").map(String.init)
        return (words.first ?? "") + words.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
    }
    /// The refusal for `trust`/`untrust`/`secret`/`control <id> on` without
    /// `--yes`: exit 4, nothing sent, and for `secret` nothing read from
    /// stdin either.
    static func confirmationRequired(_ command: String) -> ControlFailure {
        let message: String
        switch command {
        case "trust": message = "trust needs --yes: this lets the tool start and stop this service: check with the user first. Nothing was changed."
        case "control": message = "control on needs --yes: this grants control: check with the user first. It lets the tool start and stop this service. Nothing was changed."
        case "secret": message = "secret needs --yes: this stores or removes a Keychain secret this service runs with: check with the user first. Nothing was read or changed."
        default: message = "untrust needs --yes: this takes away the tool's permission to start and stop this service: check with the user first. Nothing was changed."
        }
        return ControlFailure(code: "confirmation_required", message: message, exit: 4)
    }
    /// An env-var name: the manifest's `secret_env` entry. Not `safeID`: names
    /// like `BOT_TOKEN` are exactly what this is for.
    static func safeSecretName(_ name: String) -> Bool {
        name.range(of: "^[A-Za-z_][A-Za-z0-9_]{0,63}$", options: .regularExpression) != nil
    }
    /// One non-empty line (no control characters), within the wire limit.
    static func safeSecretValue(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= secretValueLimit
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
    /// `ViewMode` raw values (#28 phase 2).
    static let viewModes = ["automatic", "manual"]
    static let folderActions = ["create", "rename", "delete", "up", "down"]
    /// `move <id> auto`: back to the automatic section (no folder).
    static let noFolder = "auto"
    static let help = """
    services-hub — observe by default; explicit per-item control
    Usage: services-hub [--json] status|list|show <id>|doctor|version|commands
           services-hub open
           services-hub scan [--system] [--hidden] [--all]
           services-hub refresh
           services-hub add|import <manifest-file>
           services-hub add --scan <key>
           services-hub hide|unhide <id|key>
           services-hub rename <id|key> <name>
           services-hub rename <id|key> --clear
           services-hub favorite|unfavorite <id|key>
           services-hub settings
           services-hub settings auto-refresh off|5m|15m|1h|6h
           services-hub settings theme retro|standard
           services-hub settings accent app|system
           services-hub settings crt-sweep|menu-bar-icon-colour on|off
           services-hub settings show-in-dock|show-in-menu-bar on|off
           services-hub settings show-system|launch-at-login on|off
           services-hub edit <id> <manifest-file>
           services-hub mode [automatic|manual]
           services-hub pick|unpick <id|key>
           services-hub folder create|delete|up|down <name>
           services-hub folder rename <name> <new-name>
           services-hub move <id|key> <folder|auto>
           services-hub remove <id>
           services-hub trust <id> --yes
           services-hub untrust <id> --yes
           services-hub secret <id> set <NAME> --yes    (value on stdin)
           services-hub secret <id> remove <NAME> --yes
           services-hub control <id> on --yes
           services-hub control <id> off
           services-hub start|stop <id>
           services-hub quit
           services-hub cli [status|install|remove]
           services-hub machine list
           services-hub machine add <name> <address> [--port N] --yes --token-stdin|--token-file <path>
           services-hub machine remove <id>
           services-hub --help
    open shows the window (launching its containing app if needed); quit quits the app
    (services keep running). For other app commands, open Services Hub first. scan lists
    listening ports and launchd jobs (read-only; system, hidden and already-added entries
    only on request), each with its section.
    list shows the enabled items and the automatic view's sections. refresh scans now and
    re-checks every item. favorite stars a row (Favorites on top). settings changes what
    Settings in the app changes; auto-refresh scans on that interval even while the app
    is closed (off by default).
    add --scan watches a scan result read-only. add/import/edit stay untrusted until
    trusted. hide/rename change only what is shown. Remove only stops monitoring.
    trust <id> --yes is the app's Trust button. Without --yes it refuses (exit 4):
    this lets the tool start and stop this service: check with the user first.
    untrust <id> --yes withdraws trust and control permission; the service keeps running.
    secret <id> set <NAME> --yes stores (or replaces) the Keychain secret NAME for a service,
    read from stdin only (never an argument, never printed), and lists NAME in the manifest's
    secret_env; secret <id> remove <NAME> --yes deletes it. Without --yes both refuse (exit 4,
    nothing read or changed): check with the user first. A manifest change needs trust again.
    Control also needs an explicit opt-in: control <id> on --yes. Without --yes it refuses
    (exit 4, nothing changed): this grants control: check with the user first.
    control <id> off takes control away again; the service keeps running.
    cli shows, links (install) or unlinks (remove) ~/.local/bin/services-hub; no app needed.
    mode manual shows only what you picked, in your folders; pick, unpick, folder and move
    change only that view (an item without a folder sits in its automatic section).
    machine add shows another computer running services-hub serve (its pairing token comes
    from stdin or a file, never the command line; it shares a secret, so it needs --yes).
    machine list shows each paired machine's last answer; their rows are read-only.
    Mutations always emit JSON; --json also selects JSON for read-only commands.
    """
    static func parse(_ arguments: [String]) throws -> Self {
        guard arguments.filter({ $0 == "--json" }).count <= 1 else { throw ControlFailure.usage }
        var words = arguments.filter { $0 != "--json" }
        if words == ["--help"] || words == ["-h"] || words.isEmpty { words = ["help"] }
        if words == ["--version"] { words = ["version"] }
        if words.count == 2 && commands.contains(words[0]) && ["--help", "-h"].contains(words[1]) { words = ["help"] }
        guard let command = words.first, commands.contains(command) else { throw ControlFailure.usage }
        var request = Self(schema: "services-hub-control/1", command: command, id: nil)
        switch command {
        case "add" where words.count == 3 && words[1] == "--scan":
            guard safeID(words[2]) else { throw ControlFailure.usage }
            request.key = words[2]
        case "add", "import":
            guard words.count == 2, !words[1].hasPrefix("-"), !words[1].isEmpty,
                  words[1].utf8.count <= 4096,
                  !words[1].unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw ControlFailure.usage }
            request.path = URL(fileURLWithPath: words[1]).standardizedFileURL.path
        case "show", "remove", "start", "stop", "hide", "unhide", "favorite", "unfavorite":
            guard words.count == 2, safeID(words[1]) else { throw ControlFailure.usage }
            request = Self(schema: request.schema, command: command, id: words[1])
        case "trust", "untrust":
            // Without --yes this parses, then refuses in `localReply` (exit 4).
            guard words.count == 2 || (words.count == 3 && words[2] == "--yes"), safeID(words[1]) else { throw ControlFailure.usage }
            request = Self(schema: request.schema, command: command, id: words[1])
            request.confirm = words.count == 3 ? true : nil
        case "secret":
            // `secret <id> set|remove <NAME> [--yes]`. Without --yes it parses,
            // then refuses in `localReply` (exit 4) before stdin is read.
            guard words.count == 4 || (words.count == 5 && words[4] == "--yes"),
                  safeID(words[1]), secretActions.contains(words[2]), safeSecretName(words[3]) else { throw ControlFailure.usage }
            request = Self(schema: request.schema, command: command, id: words[1])
            request.action = words[2]
            request.secretName = words[3]
            request.confirm = words.count == 5 ? true : nil
        case "edit":
            guard words.count == 3, safeID(words[1]), !words[2].hasPrefix("-"), !words[2].isEmpty,
                  words[2].utf8.count <= 4096,
                  !words[2].unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw ControlFailure.usage }
            request = Self(schema: request.schema, command: command, id: words[1])
            request.path = URL(fileURLWithPath: words[2]).standardizedFileURL.path
        case "cli":
            guard words.count <= 2 else { throw ControlFailure.usage }
            let action = words.count == 2 ? words[1] : "status"
            guard cliActions.contains(action) else { throw ControlFailure.usage }
            request.action = action
        case "rename":
            guard words.count == 3, safeID(words[1]) else { throw ControlFailure.usage }
            request = Self(schema: request.schema, command: command, id: words[1])
            if words[2] == "--clear" {
                request.clear = true
            } else {
                guard !words[2].hasPrefix("-"), safeName(words[2]) else { throw ControlFailure.usage }
                request.name = words[2]
            }
        case "control":
            // `control <id> on [--yes]` or `control <id> off`. `on` without
            // --yes parses, then refuses in `localReply` (exit 4).
            let rest = Array(words.dropFirst(2))
            guard words.count >= 3, safeID(words[1]), rest == ["on"] || rest == ["on", "--yes"] || rest == ["off"] else { throw ControlFailure.usage }
            request = Self(schema: request.schema, command: command, id: words[1], allowControl: words[2] == "on")
            request.confirm = rest == ["on", "--yes"] ? true : nil
        case "settings":
            if words.count == 1 { break }
            guard words.count == 3, settingAllows(words[1], words[2]) else { throw ControlFailure.usage }
            request.setting = words[1]
            request.value = words[2]
        case "mode":
            if words.count == 1 { break }
            guard words.count == 2, viewModes.contains(words[1]) else { throw ControlFailure.usage }
            request.value = words[1]
        case "pick", "unpick":
            guard words.count == 2, safeID(words[1]) else { throw ControlFailure.usage }
            request = Self(schema: request.schema, command: command, id: words[1])
        case "folder":
            guard words.count >= 3, folderActions.contains(words[1]),
                  words.count == (words[1] == "rename" ? 4 : 3),
                  words.dropFirst(2).allSatisfy({ !$0.hasPrefix("-") && safeName($0) }) else { throw ControlFailure.usage }
            request.action = words[1]
            request.folder = words[2]
            if words[1] == "rename" { request.name = words[3] }
        case "move":
            guard words.count == 3, safeID(words[1]), !words[2].hasPrefix("-"), safeName(words[2]) else { throw ControlFailure.usage }
            request = Self(schema: request.schema, command: command, id: words[1])
            request.folder = words[2]
        case "scan":
            let flags = Array(words.dropFirst())
            guard flags.allSatisfy(scanOptions.contains), Set(flags).count == flags.count else { throw ControlFailure.usage }
            request.options = flags.isEmpty ? nil : flags.sorted()
        case "machine":
            guard words.count >= 2 else { throw ControlFailure.usage }
            switch words[1] {
            case "list" where words.count == 2:
                request.action = "list"
            case "remove" where words.count == 3 && safeID(words[2]):
                request = Self(schema: request.schema, command: command, id: words[2])
                request.action = "remove"
            case "add":
                let add = try MachineAddArguments(Array(words.dropFirst(2)))
                request.action = "add"
                request.name = add.name
                request.address = add.address
                request.port = add.port
            default:
                throw ControlFailure.usage
            }
        default:
            guard words.count == 1 else { throw ControlFailure.usage }
        }
        return request
    }
    /// The argv this request stands for, so a socket peer cannot smuggle a
    /// field combination the command line could never produce.
    private var canonicalWords: [String] {
        if command == "add", let key { return ["add", "--scan", key] }
        if command == "rename" { return ["rename", id ?? ""] + [name ?? (clear == true ? "--clear" : "")] }
        if command == "scan" { return ["scan"] + (options ?? []) }
        if command == "settings" { return ["settings"] + [setting, value].compactMap { $0 } }
        if command == "secret" { return ["secret", id ?? "", action ?? "", secretName ?? ""] + (confirm == true ? ["--yes"] : []) }
        if Self.needsYes.contains(command) { return [command, id ?? ""] + (confirm == true ? ["--yes"] : []) }
        if command == "control" {
            return ["control", id ?? "", allowControl.map { $0 ? "on" : "off" } ?? ""] + (confirm == true ? ["--yes"] : [])
        }
        if command == "cli" { return ["cli", action ?? ""] }
        if command == "mode" { return ["mode"] + [value].compactMap { $0 } }
        if command == "folder" { return ["folder", action ?? "", folder ?? ""] + [name].compactMap { $0 } }
        if command == "move" { return ["move", id ?? "", folder ?? ""] }
        if command == "machine" {
            switch action {
            case "add": return ["machine", "add", name ?? "", address ?? "", "--port", port.map(String.init) ?? "", "--yes", "--token-stdin"]
            case "remove": return ["machine", "remove", id ?? ""]
            default: return ["machine"] + (action.map { [$0] } ?? [])
            }
        }
        var words = [command] + (id.map { [$0] } ?? []) + (path.map { [$0] } ?? [])
        if let allowControl { words += [allowControl ? "on" : "off"] }
        return words
    }
    func validate() throws {
        guard schema == "services-hub-control/1" else { throw ControlFailure.malformed }
        let parsed = try Self.parse(canonicalWords)
        guard parsed.command == command, parsed.id == id, parsed.path == path,
              parsed.allowControl == allowControl, (parsed.confirm ?? false) == (confirm ?? false),
              parsed.key == key, parsed.name == name, (parsed.clear ?? false) == (clear ?? false),
              parsed.options == options, parsed.setting == setting, parsed.value == value,
              parsed.action == action, parsed.secretName == secretName, parsed.folder == folder,
              parsed.address == address, parsed.port == port else { throw ControlFailure.usage }
        // The value belongs to `secret set --yes` alone, and is required there.
        if command == "secret", action == "set", confirm == true {
            guard let secretValue, Self.safeSecretValue(secretValue) else { throw ControlFailure.usage }
        } else if secretValue != nil { throw ControlFailure.usage }
        // The token never comes from argv: only `machine add` carries one, well-formed.
        guard (action == "add") == (token != nil), token.map(Self.wellFormedToken) ?? true else { throw ControlFailure.usage }
    }

    /// `shp_` + 64 lowercase hex (`PeerToken`; the CLI target does not link it).
    static func wellFormedToken(_ token: String) -> Bool {
        token.utf8.count == 68 && token.range(of: "^shp_[0-9a-f]{64}$", options: .regularExpression) != nil
    }

    /// `machine add`'s token: from stdin (`--token-stdin`) or a regular file
    /// of at most 4 KiB (`--token-file`). Surrounding whitespace is dropped.
    static func readToken(_ arguments: [String], stdin: () -> Data? = {
        var data = Data()
        while data.count <= 4_096 {
            let chunk = FileHandle.standardInput.readData(ofLength: 4_097 - data.count)
            if chunk.isEmpty { return data }
            data.append(chunk)
        }
        return nil
    }) throws -> String {
        let words = arguments.filter { $0 != "--json" }
        let data: Data?
        if words.contains("--token-stdin") {
            data = stdin()
        } else if let flag = words.firstIndex(of: "--token-file"), flag + 1 < words.count {
            let path = words[flag + 1]
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
            guard attributes?[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes?[.size] as? NSNumber, size.intValue <= 4_096 else { throw ControlFailure.invalidToken }
            data = FileManager.default.contents(atPath: path)
        } else {
            data = nil
        }
        guard let data, let text = String(data: data, encoding: .utf8) else { throw ControlFailure.invalidToken }
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard wellFormedToken(token) else { throw ControlFailure.invalidToken }
        return token
    }
}

/// `machine add <name> <address> [--port N] --yes --token-stdin|--token-file <path>`.
/// Checks the grammar only; the app checks the address's network.
struct MachineAddArguments {
    let name: String
    let address: String
    let port: Int

    init(_ args: [String]) throws {
        var positional: [String] = []
        var port: Int?
        var yes = false
        var sources = 0
        var index = 0
        while index < args.count {
            switch args[index] {
            case "--port" where index + 1 < args.count && port == nil:
                guard let value = Int(args[index + 1]), (1...65_535).contains(value) else { throw ControlFailure.usage }
                port = value
                index += 2
            case "--yes" where !yes:
                yes = true
                index += 1
            case "--token-stdin":
                sources += 1
                index += 1
            case "--token-file" where index + 1 < args.count && !args[index + 1].isEmpty:
                sources += 1
                index += 2
            default:
                guard !args[index].hasPrefix("-") else { throw ControlFailure.usage }
                positional.append(args[index])
                index += 1
            }
        }
        guard positional.count == 2, sources == 1, ControlRequest.safeName(positional[0]),
              let first = positional[0].unicodeScalars.first, CharacterSet.letters.contains(first),
              positional[1].utf8.count <= 64,
              positional[1].unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "0123456789abcdefABCDEF:.[]").contains($0) })
        else { throw ControlFailure.usage }
        guard yes else { throw ControlFailure.confirmationRequired }
        name = positional[0]
        address = positional[1]
        self.port = port ?? ControlRequest.defaultMachinePort
    }
}

extension ControlRequest {
    /// Never echo unrecognised argv, free-form labels, faults, or command paths.
    /// IDs outside this conservative public-token vocabulary are withheld.
    static func safeID(_ id: String) -> Bool {
        guard id.utf8.count <= 128,
              id.range(of: "^[A-Za-z][A-Za-z0-9_-]{0,31}(\\.[A-Za-z][A-Za-z0-9_-]{0,31})*$", options: .regularExpression) != nil else { return false }
        let lower = id.lowercased()
        return !["sk-", "sk_", "ghp_", "github_pat_", "xoxb-", "token", "secret", "password"].contains(where: lower.contains)
    }
    /// A display name: one plain line, at most 64 characters, nothing
    /// credential-shaped (the same rule the app applies to every exported name).
    static func safeName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed == name && name.count <= 64 && ControlSafety.safeLabel(name)
    }
    func localReply(version: String = "1.3.19") -> ControlEnvelope? {
        // trust/untrust/secret/control on without --yes: refused before the socket.
        if lacksYes { return .failure(command, Self.confirmationRequired(command)) }
        switch command {
        case "help": return .success(command, .object(["help": .string(Self.help)]))
        case "version": return .success(command, .object(["cli": .string(version), "app": .null, "appReason": .string("offline_command"), "protocol": .int(1)]))
        case "commands": return .success(command, .object(["commands": .array(Self.commands.map { name in
            .object(["command": .string(name), "arguments": .array(Self.catalogueArguments(name).map(ControlValue.string)),
                     "options": .array((["--json", "--help"] + Self.catalogueOptions(name)).map(ControlValue.string)), "mutation": .bool(Self.mutations.contains(name)),
                     "confirmation": .bool(name == "control" || name == "machine" || Self.needsYes.contains(name)), "offline": .bool(Self.offline.contains(name)),
                     "secrets": .bool(name == "secret" || name == "machine")])
        })]))
        default: return nil
        }
    }

    private static func catalogueArguments(_ name: String) -> [String] {
        switch name {
        case "add": return ["manifest-file|--scan key"]
        case "import": return ["manifest-file"]
        case "edit": return ["id", "manifest-file"]
        case "control": return ["id", "on|off"]
        case "secret": return ["id", "set|remove", "NAME"]
        case "cli": return ["status|install|remove"]
        case "rename": return ["id|key", "name|--clear"]
        case "hide", "unhide", "favorite", "unfavorite": return ["id|key"]
        case "settings": return [settingValues.map(\.name).joined(separator: "|"), "value"]
        case "mode": return ["automatic|manual"]
        case "pick", "unpick": return ["id|key"]
        case "folder": return ["create|rename|delete|up|down", "name", "new-name"]
        case "move": return ["id|key", "folder|auto"]
        case "show", "remove", "start", "stop", "trust", "untrust": return ["id"]
        case "machine": return ["list|add <name> <address>|remove <id>"]
        default: return []
        }
    }

    private static func catalogueOptions(_ name: String) -> [String] {
        switch name {
        case "control", "trust", "untrust", "secret": return ["--yes"]
        case "scan": return ["--system", "--hidden", "--all"]
        case "add": return ["--scan"]
        case "rename": return ["--clear"]
        case "machine": return ["--port", "--yes", "--token-stdin", "--token-file"]
        default: return []
        }
    }
}

/// Public-label check shared by the CLI parser and the app: user-visible names
/// may cross the control boundary, credential-shaped ones never.
enum ControlSafety {
    static func safeLabel(_ value: String) -> Bool {
        guard value.count <= 120,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              value.range(of: #"(?i)(token|password|secret|api[_-]?key)\s*[:=]"#, options: .regularExpression) == nil
        else { return false }
        let lower = value.lowercased()
        return !["sk-", "sk_", "ghp_", "github_pat_", "xoxb-"].contains(where: lower.contains)
    }
}

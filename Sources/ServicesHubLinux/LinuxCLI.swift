// Linux only (#40): on macOS this file compiles to nothing, so plain
// `swift build` / `swift test` there build just the shared core.
#if os(Linux)
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Where the Linux command keeps its few files: `~/.config/services-hub`
/// (`$XDG_CONFIG_HOME` honoured). `SERVICES_HUB_HOME_DIRECTORY` replaces the
/// home folder for scratch runs and then also wins over `$XDG_CONFIG_HOME`,
/// so a test never reaches the live configuration.
enum LinuxPaths {
    static func configDirectory(_ environment: [String: String]) -> String {
        if let home = environment["SERVICES_HUB_HOME_DIRECTORY"], home.hasPrefix("/") {
            return home + "/.config/services-hub"
        }
        if let xdg = environment["XDG_CONFIG_HOME"], xdg.hasPrefix("/") { return xdg + "/services-hub" }
        let home = environment["HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? NSHomeDirectory()
        return home + "/.config/services-hub"
    }
}

/// Favorites on Linux (`favorite`/`unfavorite`): scan keys in
/// `curation.json`. Display only, like the app's favorites.
struct LinuxCurationStore {
    static let fileName = "curation.json"
    static let schema = "services-hub-curation/1"

    private struct File: Codable {
        let schema: String
        let favorites: [String]
    }

    let directory: String
    var path: String { directory + "/" + Self.fileName }

    func favorites() throws -> Set<String> {
        guard let data = try OwnerOnlyFiles.read(path, maximumBytes: 256 * 1024) else { return [] }
        guard let file = try? JSONDecoder().decode(File.self, from: data), file.schema == Self.schema else {
            throw MachineStore.Failure.unreadable
        }
        return Set(file.favorites)
    }

    func set(_ key: String, favorite: Bool) throws {
        var all = try favorites()
        if favorite { all.insert(key) } else { all.remove(key) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        guard let data = try? encoder.encode(File(schema: Self.schema, favorites: all.sorted())),
              OwnerOnlyFiles.write(data, to: path) else { throw MachineStore.Failure.writeFailed }
    }
}

/// `services-hub` on Linux (#28 phase 3). No UI and no background work: every
/// command does its job and exits, except `serve`, which waits for requests
/// and scans only when one arrives. Output follows the macOS command: one
/// `services-hub-cli/1` JSON object with `--json` (mutations always), plain
/// text otherwise, the same exit codes.
struct LinuxCLI {
    var environment: [String: String] = ProcessInfo.processInfo.environment
    var readStdin: () -> Data? = { LinuxCLI.readBounded(FileHandle.standardInput) }
    var scanner: () -> [DiscoveredService] = { LinuxServiceScanner.live().scan() }
    var fetch: (PairedMachine, String) -> RemoteFetchOutcome = { RemoteMachines.fetch($0, token: $1) }
    var now: () -> Date = Date.init

    var configDirectory: String { LinuxPaths.configDirectory(environment) }
    var machines: MachineStore { MachineStore(directory: configDirectory) }
    var clients: PeerClientStore { PeerClientStore(directory: configDirectory) }
    var curation: LinuxCurationStore { LinuxCurationStore(directory: configDirectory) }

    static let mutations: Set<String> = ["favorite", "unfavorite", "pair", "machine"]
    static let commands = ["scan", "list", "favorite", "unfavorite", "serve", "pair", "machine", "version", "commands", "help"]

    static let help = """
    services-hub (Linux) — what runs on this machine; read-only
    Usage: services-hub [--json] scan [--system]
           services-hub [--json] list
           services-hub favorite|unfavorite <key>
           services-hub serve [--port N] [--lan] [--tailscale] [--bind ADDRESS]...
           services-hub pair --name NAME --yes [--token-file PATH]
           services-hub pair list
           services-hub pair revoke <id>
           services-hub machine add NAME ADDRESS [--port N] --yes --token-stdin|--token-file PATH
           services-hub machine remove <id|name>
           services-hub machine list
           services-hub version|commands|help
    scan lists this user's listening ports and running systemd user units with their section
    (system/desktop entries only with --system). list shows the sections, favorites first.
    serve answers paired machines' scan requests (127.0.0.1 only unless --lan/--tailscale);
    it scans only when asked. pair creates a token for one client and prints it once:
    it shares a secret, so it needs --yes. machine add stores another machine's token
    (from stdin or a file, never the command line) and also needs --yes.
    Mutations always emit JSON; --json also selects JSON for read-only commands.
    """

    struct Output {
        var envelope: ControlEnvelope
        var json: Bool
        /// Human text for stdout (nil: the envelope's `text`).
        var human: String? = nil
        /// A note for stderr in human mode.
        var note: String? = nil
        var exit: Int32 { envelope.error?.exit ?? 0 }
    }

    static let confirmationRequired = ControlFailure(
        code: "confirmation_required",
        message: "This shares a secret: check with the user first. Add --yes once they agreed.", exit: 4)

    static func failure(_ code: String, _ message: String, exit: Int32) -> ControlFailure {
        ControlFailure(code: code, message: message, exit: exit)
    }

    // MARK: - Dispatch

    func execute(_ arguments: [String]) -> Output {
        let jsonCount = arguments.filter { $0 == "--json" }.count
        var words = arguments.filter { $0 != "--json" }
        if words.isEmpty || words == ["--help"] || words == ["-h"] { words = ["help"] }
        if words == ["--version"] { words = ["version"] }
        let command = words.first.flatMap { Self.commands.contains($0) ? $0 : nil }
        let json = jsonCount > 0 || command.map(Self.mutations.contains) == true
        guard jsonCount <= 1, let command else { return Output(envelope: .failure(command, .usage), json: json) }
        if words.count == 2 && ["--help", "-h"].contains(words[1]) {
            return Output(envelope: .success(command, .object(["help": .string(Self.help)])), json: json)
        }
        let args = Array(words.dropFirst())
        let result: Result<ControlValue, ControlFailure>
        var human: String?
        var note: String?
        switch command {
        case "help": result = args.isEmpty ? .success(.object(["help": .string(Self.help)])) : .failure(.usage)
        case "version":
            result = args.isEmpty ? .success(.object(["cli": .string(Self.version), "platform": .string("linux"),
                                                      "app": .null, "appReason": .string("offline_command"),
                                                      "protocol": .int(1), "peerSchema": .string(PeerScan.schema)]))
                                  : .failure(.usage)
        case "commands": result = args.isEmpty ? .success(Self.catalogue()) : .failure(.usage)
        case "scan": result = scan(args)
        case "list": result = args.isEmpty ? list() : .failure(.usage)
        case "favorite", "unfavorite": result = favorite(args, on: command == "favorite")
        case "pair":
            let reply = pair(args)
            result = reply.result
            human = reply.human
            note = reply.note
        case "machine": result = machine(args)
        case "serve": result = .failure(.usage) // handled by `main`, which keeps running
        default: result = .failure(.usage)
        }
        switch result {
        case .success(let value): return Output(envelope: .success(command, value), json: json, human: human, note: note)
        case .failure(let error): return Output(envelope: .failure(command, error), json: json)
        }
    }

    /// The version the macOS command reports, kept in one place.
    static var version: String {
        if case .object(let fields)? = ControlRequest(schema: "services-hub-control/1", command: "version", id: nil).localReply()?.result,
           case .string(let value)? = fields["cli"] { return value }
        return "unknown"
    }

    static func catalogue() -> ControlValue {
        let rows: [(String, [String], [String], Bool)] = [
            ("scan", [], ["--system"], false), ("list", [], [], false),
            ("favorite", ["key"], [], false), ("unfavorite", ["key"], [], false),
            ("serve", [], ["--port", "--lan", "--tailscale", "--bind"], false),
            ("pair", ["list|revoke <id>"], ["--name", "--yes", "--token-file"], true),
            ("machine", ["add|remove|list"], ["--port", "--yes", "--token-stdin", "--token-file"], true),
            ("version", [], [], false), ("commands", [], [], false), ("help", [], [], false),
        ]
        return .object(["commands": .array(rows.map { name, arguments, options, secrets in
            .object(["command": .string(name), "arguments": .array(arguments.map(ControlValue.string)),
                     "options": .array((["--json", "--help"] + options).map(ControlValue.string)),
                     "mutation": .bool(mutations.contains(name)), "confirmation": .bool(secrets),
                     "offline": .bool(true), "secrets": .bool(secrets)])
        })])
    }

    // MARK: - scan, list, favorite

    func scan(_ args: [String]) -> Result<ControlValue, ControlFailure> {
        guard args.isEmpty || args == ["--system"] else { return .failure(.usage) }
        let rows = scanner()
        let favorites = (try? curation.favorites()) ?? []
        let shown = rows.filter { args == ["--system"] || !$0.system }
        return .success(.object([
            "results": .array(shown.compactMap { Self.scanRow($0, favorite: favorites.contains($0.id)) }),
            "counts": .object(["total": .int(rows.count), "shown": .int(shown.count), "system": .int(rows.filter(\.system).count)]),
            "scannedAt": .string(PeerTime.string(now())), "fresh": .bool(true),
        ]))
    }

    static func label(_ value: String?) -> ControlValue {
        value.flatMap { ControlSafety.safeLabel($0) ? .string($0) : nil } ?? .null
    }

    /// The macOS `scan` row's fields; `launchdLabel` holds the systemd unit.
    static func scanRow(_ row: DiscoveredService, favorite: Bool) -> ControlValue? {
        guard ControlRequest.safeID(row.id) else { return nil }
        return .object([
            "key": .string(row.id), "name": label(row.name), "suggestedName": label(row.name),
            "renamed": .bool(false), "hidden": .bool(false), "inList": .bool(false),
            "group": .string(row.group.rawValue), "system": .bool(row.system),
            "ports": .array(row.endpoints.map { .object(["proto": .string($0.proto), "address": .string($0.address), "port": .int($0.port)]) }),
            "pid": row.pid.map(ControlValue.int) ?? .null,
            "process": label(row.process), "app": label(row.app), "launchdLabel": label(row.launchdLabel),
            // On Linux the job label is the systemd user unit; also under its own name.
            "unit": label(row.launchdLabel),
            "addable": .bool(false), "section": .string(row.section.rawValue), "favorite": .bool(favorite),
            "pageURL": row.pageURL.map(ControlValue.string) ?? .null,
        ])
    }

    /// The macOS `list`'s `sections` for this machine's scan: favorites first,
    /// then dashboards, gateways, servers, jobs, system (count only).
    static func sections(_ rows: [DiscoveredService], favorites: Set<String>, pageURL: (DiscoveredService) -> String? = { $0.pageURL }) -> ControlValue {
        let scans = rows.map { row in
            AutomaticScanInput(key: row.id, name: row.name, section: row.section, firstPort: row.ports.first, pageURL: pageURL(row))
        }
        let favoriteKeys = Set(favorites.map { AutomaticLayout.storageKey(.scan($0)) })
        let entries = AutomaticLayout.entries(items: [], scans: scans, favorites: favoriteKeys)
        return .array(AutomaticLayout.groups(entries, showHidden: false).map { group in
            let shown: [ControlValue] = group.section == .system ? [] : group.entries.compactMap { entry in
                guard case .scan(let key) = entry.ref else { return nil }
                return .object(["kind": .string("scan"), "key": ControlRequest.safeID(key) ? .string(key) : .null,
                                "name": label(entry.name), "section": .string(entry.section.rawValue),
                                "pageURL": entry.pageURL.map(ControlValue.string) ?? .null])
            }
            return .object(["section": .string(group.section?.rawValue ?? "favorites"),
                            "count": .int(group.entries.count), "rows": .array(shown)])
        })
    }

    func list() -> Result<ControlValue, ControlFailure> {
        let rows = scanner()
        let favorites = (try? curation.favorites()) ?? []
        return .success(.object(["sections": Self.sections(rows, favorites: favorites),
                                 "lastScanAt": .string(PeerTime.string(now()))]))
    }

    func favorite(_ args: [String], on: Bool) -> Result<ControlValue, ControlFailure> {
        guard args.count == 1, ControlRequest.safeID(args[0]) else { return .failure(.usage) }
        let key = args[0]
        let stored = (try? curation.favorites()) ?? []
        // Starring needs the key in a scan now; unstarring a stored key never does.
        if on || !stored.contains(key) {
            guard scanner().contains(where: { $0.id == key }) else {
                return .failure(Self.failure("not_found", "No scan result with that key. Run scan first.", exit: 6))
            }
        }
        do { try curation.set(key, favorite: on) } catch {
            return .failure(Self.failure("store_refused", "The favorites file is unreadable or not private; nothing written.", exit: 5))
        }
        return .success(.object(["target": .string("scan"), "favorite": .bool(on), "processAction": .string("none")]))
    }

    // MARK: - pair

    struct PairReply {
        var result: Result<ControlValue, ControlFailure>
        var human: String? = nil
        var note: String? = nil
    }

    func pair(_ args: [String]) -> PairReply {
        if args == ["list"] {
            do {
                let all = try clients.clients()
                return PairReply(result: .success(.object(["clients": .array(all.map(Self.clientRow))])))
            } catch {
                return PairReply(result: .failure(Self.failure("store_refused", "The paired-clients file is unreadable or not private.", exit: 5)))
            }
        }
        if args.count == 2 && args[0] == "revoke" {
            guard args[1].range(of: "^c[0-9a-f]{8}$", options: .regularExpression) != nil else { return PairReply(result: .failure(.usage)) }
            do {
                let client = try clients.revoke(args[1], now: now())
                return PairReply(result: .success(.object(["client": Self.clientRow(client), "revoked": .bool(true)])))
            } catch PeerClientStore.Failure.notFound {
                return PairReply(result: .failure(Self.failure("not_found", "No paired client with that id. Run pair list.", exit: 6)))
            } catch {
                return PairReply(result: .failure(Self.failure("store_refused", "The paired-clients file is unreadable or not private; nothing written.", exit: 5)))
            }
        }
        var name: String?
        var tokenFile: String?
        var yes = false
        var index = 0
        while index < args.count {
            switch args[index] {
            case "--name" where index + 1 < args.count && name == nil: name = args[index + 1]; index += 2
            case "--token-file" where index + 1 < args.count && tokenFile == nil: tokenFile = args[index + 1]; index += 2
            case "--yes" where !yes: yes = true; index += 1
            default: return PairReply(result: .failure(.usage))
            }
        }
        guard let name, MachineStore.validName(name) else { return PairReply(result: .failure(.usage)) }
        guard yes else { return PairReply(result: .failure(Self.confirmationRequired)) }
        if let tokenFile, FileManager.default.fileExists(atPath: tokenFile) || tokenFile.isEmpty {
            return PairReply(result: .failure(Self.failure("file_exists", "The token file already exists; nothing written.", exit: 5)))
        }
        let created: (client: PeerClientStore.Client, token: String)
        do { created = try clients.pair(name: name, now: now()) } catch {
            return PairReply(result: .failure(Self.failure("store_refused", "Could not store the new client (file unreadable, not private, or 64 clients); nothing paired.", exit: 5)))
        }
        var fields: [String: ControlValue] = ["client": Self.clientRow(created.client),
                                              "humanStep": .string("Give this token to that machine once: services-hub machine add … --token-stdin, or Settings › Machines.")]
        if let tokenFile {
            guard Self.writeNewPrivateFile(tokenFile, Array((created.token + "\n").utf8)) else {
                _ = try? clients.revoke(created.client.id, now: now())
                return PairReply(result: .failure(Self.failure("write_failed", "Could not write the token file; the new client was revoked.", exit: 5)))
            }
            fields["tokenFile"] = .string(tokenFile)
            return PairReply(result: .success(.object(fields)), human: "Paired \(name) as \(created.client.id). Token written to the file (0600).")
        }
        fields["token"] = .string(created.token)
        // Human mode: the token alone on stdout so it can be piped; the rest on stderr.
        return PairReply(result: .success(.object(fields)), human: created.token,
                         note: "Paired \(name) as \(created.client.id). The token is shown once; revoke with: services-hub pair revoke \(created.client.id)")
    }

    static func clientRow(_ client: PeerClientStore.Client) -> ControlValue {
        .object(["id": .string(client.id), "name": label(client.name), "createdAt": .string(client.createdAt),
                 "revoked": .bool(client.revoked), "revokedAt": client.revokedAt.map(ControlValue.string) ?? .null])
    }

    /// A new file only (never replaces one), 0600.
    static func writeNewPrivateFile(_ path: String, _ bytes: [UInt8]) -> Bool {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        let ok = bytes.withUnsafeBytes { raw in Glibcish.write(fd, raw.baseAddress, raw.count) == raw.count } && fsync(fd) == 0
        close(fd)
        if !ok { unlink(path) }
        return ok
    }

    private enum Glibcish {
        #if canImport(Glibc)
        static let write: @convention(c) (Int32, UnsafeRawPointer?, Int) -> Int = Glibc.write
        #else
        static let write: @convention(c) (Int32, UnsafeRawPointer?, Int) -> Int = Darwin.write
        #endif
    }

    // MARK: - machine

    func machine(_ args: [String]) -> Result<ControlValue, ControlFailure> {
        guard let verb = args.first else { return .failure(.usage) }
        switch verb {
        case "list":
            guard args.count == 1 else { return .failure(.usage) }
            return machineList()
        case "remove":
            guard args.count == 2 else { return .failure(.usage) }
            do {
                let removed = try machines.remove(args[1])
                return .success(.object(["removed": .bool(true), "id": .string(removed.id)]))
            } catch MachineStore.Failure.notFound {
                return .failure(Self.failure("not_found", "No paired machine with that id or name.", exit: 6))
            } catch {
                return .failure(Self.failure("store_refused", "The machines file is unreadable or not private; nothing written.", exit: 5))
            }
        case "add":
            return machineAdd(Array(args.dropFirst()))
        default:
            return .failure(.usage)
        }
    }

    func machineAdd(_ args: [String]) -> Result<ControlValue, ControlFailure> {
        var positional: [String] = []
        var port = PeerScan.defaultPort
        var portSet = false
        var yes = false
        var fromStdin = false
        var file: String?
        var index = 0
        while index < args.count {
            let word = args[index]
            switch word {
            case "--port" where index + 1 < args.count && !portSet:
                guard let value = Int(args[index + 1]), (1...65_535).contains(value) else { return .failure(.usage) }
                port = value; portSet = true; index += 2
            case "--yes" where !yes: yes = true; index += 1
            case "--token-stdin" where !fromStdin && file == nil: fromStdin = true; index += 1
            case "--token-file" where index + 1 < args.count && file == nil && !fromStdin: file = args[index + 1]; index += 2
            default:
                guard !word.hasPrefix("-") else { return .failure(.usage) }
                positional.append(word); index += 1
            }
        }
        guard positional.count == 2, fromStdin || file != nil else { return .failure(.usage) }
        guard yes else { return .failure(Self.confirmationRequired) }
        let raw: Data?
        if let file { raw = Self.readTokenFile(file) } else { raw = readStdin() }
        guard let raw, let token = PeerToken.parse(String(decoding: raw, as: UTF8.self)) else {
            return .failure(Self.failure("invalid_token", "No well-formed token on stdin or in the file (shp_ + 64 hex).", exit: 2))
        }
        do {
            let machine = try machines.add(name: positional[0], address: positional[1], port: port, token: token, now: now())
            return .success(.object(["machine": Self.machineRow(machine), "processAction": .string("none")]))
        } catch let failure as MachineStore.Failure {
            switch failure {
            case .invalidName: return .failure(Self.failure("invalid_name", "The name must be one plain line of at most 64 characters, starting with a letter.", exit: 2))
            case .invalidAddress: return .failure(Self.failure("invalid_address", "The address must be an IP literal on the loopback, the local network or Tailscale.", exit: 2))
            case .duplicate: return .failure(Self.failure("duplicate", "A machine with that name is already paired.", exit: 5))
            case .tooMany: return .failure(Self.failure("too_many", "At most 32 machines can be paired.", exit: 5))
            default: return .failure(Self.failure("store_refused", "The machines file is unreadable or not private; nothing written.", exit: 5))
            }
        } catch {
            return .failure(Self.failure("store_refused", "The machines file is unreadable or not private; nothing written.", exit: 5))
        }
    }

    static func machineRow(_ machine: PairedMachine) -> ControlValue {
        .object(["id": .string(machine.id), "name": label(machine.name), "address": .string(machine.address),
                 "port": .int(machine.port), "addedAt": .string(machine.addedAt)])
    }

    /// Each paired machine, asked for a scan now (in parallel): its status,
    /// and its sections when it answered. An unreachable machine says so.
    func machineList() -> Result<ControlValue, ControlFailure> {
        let entries: [MachineStore.Entry]
        do { entries = try machines.entries() } catch {
            return .failure(Self.failure("store_refused", "The machines file is unreadable or not private.", exit: 5))
        }
        var states = entries.map { RemoteMachineState(machine: $0.machine) }
        let lock = NSLock()
        let fetch = self.fetch
        let now = self.now
        DispatchQueue.concurrentPerform(iterations: entries.count) { index in
            let outcome = fetch(entries[index].machine, entries[index].token)
            let at = now()
            lock.lock(); states[index].apply(outcome, at: at); lock.unlock()
        }
        return .success(.object(["machines": .array(states.map(Self.machineState))]))
    }

    static func machineState(_ state: RemoteMachineState) -> ControlValue {
        guard case .object(var fields) = machineRow(state.machine) else { return .null }
        fields["status"] = .string(state.status.rawValue)
        fields["lastSeen"] = state.lastSeen.map { .string(PeerTime.string($0)) } ?? .null
        fields["platform"] = state.platform.map(ControlValue.string) ?? .null
        fields["sections"] = state.status == .reachable
            ? sections(state.results, favorites: [], pageURL: { RemoteMachines.openURL($0, machine: state.machine) })
            : .null
        return .object(fields)
    }

    // MARK: - Input

    static func readTokenFile(_ path: String) -> Data? {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= 4_096 else { return nil }
        return FileManager.default.contents(atPath: path)
    }

    static func readBounded(_ handle: FileHandle, limit: Int = 4_096) -> Data? {
        var data = Data()
        while data.count <= limit {
            let chunk = handle.readData(ofLength: limit + 1 - data.count)
            if chunk.isEmpty { return data }
            data.append(chunk)
        }
        return nil
    }

    // MARK: - serve

    struct ServeOptions: Equatable {
        var port = PeerScan.defaultPort
        var lan = false
        var tailscale = false
        var bind: [String] = []
    }

    static func parseServe(_ args: [String]) -> ServeOptions? {
        var options = ServeOptions()
        var portSet = false
        var index = 0
        while index < args.count {
            switch args[index] {
            case "--port" where index + 1 < args.count && !portSet:
                guard let value = Int(args[index + 1]), (0...65_535).contains(value) else { return nil }
                options.port = value; portSet = true; index += 2
            case "--lan" where !options.lan: options.lan = true; index += 1
            case "--tailscale" where !options.tailscale: options.tailscale = true; index += 1
            case "--bind" where index + 1 < args.count:
                options.bind.append(args[index + 1]); index += 2
            default: return nil
            }
        }
        return options
    }
}
#endif

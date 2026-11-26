import Foundation

@main
struct ControlProtocolTests {
    static func main() throws {
        for args in [["add", "/fixture/manifest.json"], ["import", "/fixture/manifest.json"],
                     ["remove", "org.example.worker"], ["control", "org.example.worker", "on", "--yes"],
                     ["control", "org.example.worker", "off"], ["start", "org.example.worker"], ["stop", "org.example.worker"]] {
            let mutation = try ControlRequest.parse(args)
            try mutation.validate()
        }
        // Scan/curation grammar: every accepted argv validates as its own wire form.
        for args in [["open"], ["scan"], ["scan", "--system"], ["scan", "--hidden", "--system"], ["scan", "--all"],
                     ["add", "--scan", "port-8080-node"], ["hide", "job-ai-hermes-gateway"], ["unhide", "org.example.worker"],
                     ["rename", "port-8080-node", "Open WebUI"], ["rename", "org.example.worker", "--clear"]] {
            let parsed = try ControlRequest.parse(args)
            try parsed.validate()
            let wire = try JSONDecoder().decode(ControlRequest.self, from: JSONEncoder().encode(parsed))
            try wire.validate()
        }
        // #28: favorite, refresh and settings grammar, same wire round trip.
        for args in [["refresh"], ["favorite", "port-8080-node"], ["unfavorite", "org.example.worker"], ["settings"],
                     ["settings", "auto-refresh", "off"], ["settings", "auto-refresh", "5m"], ["settings", "auto-refresh", "15m"],
                     ["settings", "auto-refresh", "1h"], ["settings", "auto-refresh", "6h"], ["refresh", "--json"]] {
            let parsed = try ControlRequest.parse(args)
            try parsed.validate()
            let wire = try JSONDecoder().decode(ControlRequest.self, from: JSONEncoder().encode(parsed))
            try wire.validate()
        }
        let setting = try ControlRequest.parse(["settings", "auto-refresh", "1h"])
        precondition(setting.setting == "auto-refresh" && setting.value == "1h" && setting.id == nil, "settings fields")
        let plainSettings = try ControlRequest.parse(["settings"])
        precondition(plainSettings.value == nil && plainSettings.setting == nil, "plain settings reads")
        let favorite = try ControlRequest.parse(["favorite", "port-8080-node"])
        precondition(favorite.id == "port-8080-node", "favorite target")
        precondition(ControlRequest.mutations.contains("favorite") && ControlRequest.mutations.contains("unfavorite")
                     && ControlRequest.mutations.contains("settings") && !ControlRequest.mutations.contains("refresh"), "mutation set")
        precondition(ControlRequest.autoRefreshValues == ["off", "5m", "15m", "1h", "6h"], "documented auto-refresh values")
        for bad in [["refresh", "--all"], ["refresh", "now"], ["favorite"], ["favorite", "/private/path"], ["favorite", "a", "b"],
                    ["unfavorite"], ["favorite", "org.example.secret-token"], ["settings", "auto-refresh"],
                    ["settings", "auto-refresh", "2m"], ["settings", "auto-refresh", "5m", "x"], ["settings", "theme", "blue"],
                    ["settings", "--json", "--json"]] {
            do { _ = try ControlRequest.parse(bad); fatalError("accepted \(bad)") }
            catch let error as ControlFailure { precondition(error.exit == 2) }
        }
        var forgedSettings = try ControlRequest.parse(["settings"])
        forgedSettings.value = "5m"
        do { try forgedSettings.validate(); fatalError("settings value without a setting accepted") } catch {}
        var forgedFavorite = try ControlRequest.parse(["favorite", "org.example.worker"])
        forgedFavorite.setting = "auto-refresh"
        do { try forgedFavorite.validate(); fatalError("favorite with a setting accepted") } catch {}
        let forgedRefresh = ControlRequest(schema: "services-hub-control/1", command: "refresh", id: "org.example.worker")
        do { try forgedRefresh.validate(); fatalError("refresh with an id accepted") } catch {}
        guard case .object(let catalogue)? = try ControlRequest.parse(["commands"]).localReply()?.result,
              case .array(let entries)? = catalogue["commands"] else { fatalError("catalogue") }
        func entry(_ name: String) -> [String: ControlValue]? {
            for case .object(let fields) in entries where fields["command"] == .string(name) { return fields }
            return nil
        }
        precondition(entry("favorite")?["arguments"] == .array([.string("id|key")]) && entry("favorite")?["mutation"] == .bool(true), "catalogue: favorite")
        precondition(entry("refresh")?["mutation"] == .bool(false) && entry("refresh")?["offline"] == .bool(false), "catalogue: refresh")
        precondition(entry("settings")?["arguments"] == .array([.string(ControlRequest.settingValues.map(\.name).joined(separator: "|")), .string("value")]),
                     "catalogue: settings")
        try testTrustCLIEditSettingsQuit(entry)
        try testSecretGrammar(entry)
        try testControlOnNeedsYes(entry)
        let help = try ControlRequest.parse(["help"]).localReply()?.result?.text ?? ""
        precondition(help.contains("settings auto-refresh off|5m|15m|1h|6h") && help.contains("favorite|unfavorite <id|key>")
                     && help.contains("services-hub refresh"), "help names the new commands")
        // #28 phase 2: mode, pick, unpick, folder and move grammar, same wire round trip.
        for args in [["mode"], ["mode", "automatic"], ["mode", "manual"], ["pick", "port-8080-node"], ["unpick", "org.example.worker"],
                     ["folder", "create", "TOOLS"], ["folder", "create", "Home lab"], ["folder", "rename", "TOOLS", "Tools stack"],
                     ["folder", "delete", "TOOLS"], ["folder", "up", "TOOLS"], ["folder", "down", "TOOLS"],
                     ["move", "port-8080-node", "TOOLS"], ["move", "org.example.worker", "auto"], ["move", "org.example.worker", "Home lab"]] {
            let parsed = try ControlRequest.parse(args)
            try parsed.validate()
            let wire = try JSONDecoder().decode(ControlRequest.self, from: JSONEncoder().encode(parsed))
            try wire.validate()
            precondition(ControlRequest.mutations.contains(args[0]), "\(args[0]) is a mutation (always JSON)")
        }
        let renameFolder = try ControlRequest.parse(["folder", "rename", "TOOLS", "Tools stack"])
        precondition(renameFolder.action == "rename" && renameFolder.folder == "TOOLS" && renameFolder.name == "Tools stack" && renameFolder.id == nil, "folder rename fields")
        let move = try ControlRequest.parse(["move", "port-8080-node", "auto"])
        precondition(move.id == "port-8080-node" && move.folder == ControlRequest.noFolder && move.action == nil, "move fields")
        let setMode = try ControlRequest.parse(["mode", "manual"]), readMode = try ControlRequest.parse(["mode"])
        precondition(setMode.value == "manual" && readMode.value == nil, "mode fields")
        for bad in [["mode", "grid"], ["mode", "manual", "x"], ["pick"], ["pick", "/private/path"], ["pick", "a", "b"], ["unpick"],
                    ["unpick", "org.example.secret-token"], ["folder"], ["folder", "create"], ["folder", "make", "TOOLS"],
                    ["folder", "create", "TOOLS", "x"], ["folder", "rename", "TOOLS"], ["folder", "create", "-x"],
                    ["folder", "create", " padded"], ["folder", "create", "token=abc"], ["folder", "create", String(repeating: "n", count: 65)],
                    ["folder", "rename", "TOOLS", "sk-abcdef"], ["move", "port-8080-node"], ["move", "port-8080-node", "--auto"],
                    ["move", "/private/path", "TOOLS"], ["move", "port-8080-node", "TOOLS", "x"]] {
            do { _ = try ControlRequest.parse(bad); fatalError("accepted \(bad)") }
            catch let error as ControlFailure { precondition(error.exit == 2) }
        }
        var forgedMove = try ControlRequest.parse(["move", "port-8080-node", "TOOLS"])
        forgedMove.action = "delete"
        do { try forgedMove.validate(); fatalError("move with an action accepted") } catch {}
        var forgedPick = try ControlRequest.parse(["pick", "port-8080-node"])
        forgedPick.folder = "TOOLS"
        do { try forgedPick.validate(); fatalError("pick with a folder accepted") } catch {}
        var forgedFolder = try ControlRequest.parse(["folder", "delete", "TOOLS"])
        forgedFolder.name = "Other"
        do { try forgedFolder.validate(); fatalError("folder delete with a new name accepted") } catch {}
        var forgedMode = try ControlRequest.parse(["favorite", "port-8080-node"])
        forgedMode.value = "manual"
        do { try forgedMode.validate(); fatalError("favorite with a mode accepted") } catch {}
        precondition(entry("mode")?["arguments"] == .array([.string("automatic|manual")]) && entry("pick")?["arguments"] == .array([.string("id|key")])
                     && entry("move")?["arguments"] == .array([.string("id|key"), .string("folder|auto")])
                     && entry("folder")?["mutation"] == .bool(true), "catalogue: phase 2 commands")
        precondition(help.contains("mode [automatic|manual]") && help.contains("pick|unpick <id|key>")
                     && help.contains("folder rename <name> <new-name>") && help.contains("move <id|key> <folder|auto>"), "help names the phase 2 commands")
        precondition((try? ControlRequest.parse(["scan", "--system", "--hidden"]))?.options == ["--hidden", "--system"], "scan flags are canonical")
        precondition((try? ControlRequest.parse(["rename", "port-8080-node", "Open WebUI"]))?.name == "Open WebUI")
        for bad in [["open", "extra"], ["scan", "--system", "--system"], ["scan", "--everything"], ["add", "--scan"], ["add", "--scan", "/tmp/x"],
                    ["rename", "port-8080-node"], ["rename", "port-8080-node", "a", "b"], ["rename", "port-8080-node", "-x"],
                    ["rename", "port-8080-node", "sk-abcdef"], ["rename", "port-8080-node", " padded"], ["rename", "port-8080-node", String(repeating: "n", count: 65)],
                    ["hide"], ["hide", "/private/path"], ["list", "--all"]] {
            do { _ = try ControlRequest.parse(bad); fatalError("accepted \(bad)") }
            catch let error as ControlFailure { precondition(error.exit == 2) }
        }
        // A socket peer cannot smuggle a field combination argv could never make.
        var forged = try ControlRequest.parse(["hide", "org.example.worker"])
        forged.name = "extra"
        do { try forged.validate(); fatalError("forged hide accepted") } catch {}
        var forgedScan = try ControlRequest.parse(["scan"])
        forgedScan.options = ["--system", "--hidden"]
        do { try forgedScan.validate(); fatalError("non-canonical scan accepted") } catch {}
        var forgedRename = try ControlRequest.parse(["rename", "org.example.worker", "--clear"])
        forgedRename.name = "Both"
        do { try forgedRename.validate(); fatalError("rename with name and clear accepted") } catch {}
        let named = ControlServiceSnapshot(id: "org.example.named", mode: "cooperative", kind: "server", trusted: false, wanted: nil,
                                           running: false, fault: false, pending: nil, observedAt: nil,
                                           name: "password=hunter2", hidden: true, controlChannel: "none")
        guard case .object(let fields) = named.value(now: Date()) else { fatalError() }
        precondition(fields["name"] == .null && fields["nameReason"] == .string("withheld_unsafe_name"), "credential-shaped names are withheld")
        precondition(fields["hidden"] == .bool(true) && fields["controlChannel"] == .string("none"))
        guard case .object(let doctor)? = ControlSnapshot(services: [named]).reply(try ControlRequest.parse(["doctor"])).result else { fatalError() }
        precondition(doctor["untrusted"] == .int(0), "observe-only rows need no trust review")
        let request = try ControlRequest.parse(["show", "org.example.worker", "--json"])
        precondition(request.command == "show" && request.id == "org.example.worker")
        let reply = ControlEnvelope.success("status", .object(["running": .bool(true)]))
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reply)) as! [String: Any]
        precondition(object["schema"] as? String == "services-hub-cli/1")
        precondition(object["ok"] as? Bool == true && object["error"] == nil)
        do {
            _ = try ControlRequest.parse(["start", "private-token"])
            fatalError("mutation accepted")
        } catch let error as ControlFailure {
            precondition(error.exit == 2 && !error.message.contains("private-token"))
        }
        let row = ControlServiceSnapshot(id: "org.example.worker", mode: "cooperative", kind: "daemon", trusted: false, wanted: nil, running: true, fault: true, pending: "stop", observedAt: Date())
        let snapshot = ControlSnapshot(services: [row])
        for command in ["status", "list", "doctor", "show"] {
            let req = try ControlRequest.parse([command] + (command == "show" ? [row.id!] : []))
            let answer = snapshot.reply(req)
            precondition(answer.ok)
            _ = try answer.validated(for: req)
        }
        // #28: list rows carry their section and star; list adds the automatic view.
        var sectioned = ControlSnapshot(services: [ControlServiceSnapshot(id: "org.example.web", mode: "cooperative", kind: "server",
            trusted: true, wanted: nil, running: true, fault: false, pending: nil, observedAt: nil,
            section: "dashboards", favorite: true)])
        sectioned.sections = .array([.object(["section": .string("favorites"), "count": .int(1), "rows": .array([])])])
        guard case .object(let listed)? = sectioned.reply(try ControlRequest.parse(["list"])).result,
              case .array(let listedRows)? = listed["services"], case .object(let listedRow)? = listedRows.first else { fatalError("list") }
        precondition(listedRow["section"] == .string("dashboards") && listedRow["favorite"] == .bool(true), "list row section and favorite")
        precondition(listed["sections"] != nil && listed["lastScanAt"] == .null, "list carries sections and the last scan time")
        guard case .object(let plain)? = snapshot.reply(try ControlRequest.parse(["list"])).result else { fatalError() }
        precondition(plain["sections"] == nil, "a snapshot without sections stays as before")
        guard case .object(let status)? = sectioned.reply(try ControlRequest.parse(["status"])).result else { fatalError() }
        precondition(status["sections"] == nil, "status is unchanged")
        let missing = snapshot.reply(try ControlRequest.parse(["show", "org.example.missing"]))
        precondition(missing.error?.exit == 6)
        for id in ["org.example.worker\n", "org.example.worker\r", "/private/path", "org.example.secret-token"] {
            precondition(!ControlRequest.safeID(id))
        }
        precondition(ControlRequest.safeID("worker"))
        for code: Int32 in 1...6 {
            let envelope = ControlEnvelope.failure("status", ControlFailure(code: "test", message: "Safe failure", exit: code))
            let decoded = try JSONDecoder().decode(ControlEnvelope.self, from: JSONEncoder().encode(envelope))
            precondition(decoded.error?.exit == code)
        }
        // #28 phase 3: machine add|remove|list. The token never comes from argv,
        // --yes is required (exit 4), and a socket peer cannot forge fields.
        let token = "shp_" + String(repeating: "0f", count: 32)
        for args in [["machine", "list"], ["machine", "remove", "build-box"]] {
            let parsed = try ControlRequest.parse(args)
            try parsed.validate()
            try JSONDecoder().decode(ControlRequest.self, from: JSONEncoder().encode(parsed)).validate()
        }
        var machineAdd = try ControlRequest.parse(["machine", "add", "Build box", "100.64.0.12", "--port", "7799", "--yes", "--token-file", "/tmp/t"])
        precondition(machineAdd.action == "add" && machineAdd.name == "Build box" && machineAdd.address == "100.64.0.12" && machineAdd.port == 7799)
        do { try machineAdd.validate(); fatalError("add without a token accepted") } catch {}
        machineAdd.token = token
        try machineAdd.validate()
        try JSONDecoder().decode(ControlRequest.self, from: JSONEncoder().encode(machineAdd)).validate()
        let defaultPort = try ControlRequest.parse(["machine", "add", "Box", "10.0.0.2", "--yes", "--token-stdin"])
        precondition(defaultPort.port == ControlRequest.defaultMachinePort)
        var badToken = machineAdd
        badToken.token = "secret"
        do { try badToken.validate(); fatalError("malformed token accepted") } catch {}
        var smuggled = try ControlRequest.parse(["machine", "list"])
        smuggled.token = token
        do { try smuggled.validate(); fatalError("token on list accepted") } catch {}
        var forgedAddress = try ControlRequest.parse(["machine", "remove", "build-box"])
        forgedAddress.address = "10.0.0.2"
        do { try forgedAddress.validate(); fatalError("remove with an address accepted") } catch {}
        do { _ = try ControlRequest.parse(["machine", "add", "Box", "10.0.0.2", "--token-stdin"]); fatalError("add without --yes accepted") }
        catch let error as ControlFailure { precondition(error.exit == 4 && error.code == "confirmation_required" && error.message.hasPrefix("This shares a secret: check with the user first")) }
        for bad in [["machine"], ["machine", "list", "x"], ["machine", "remove"], ["machine", "remove", "/private/path"],
                    ["machine", "add", "Box", "10.0.0.2", "--yes"], ["machine", "add", "Box", "10.0.0.2", "--yes", "--token", token],
                    ["machine", "add", "Box", "10.0.0.2", "--yes", "--token-stdin", "--token-file", "/tmp/t"],
                    ["machine", "add", "Box", "gx.example.net", "--yes", "--token-stdin"], ["machine", "add", "Box", "10.0.0.2", "--port", "0", "--yes", "--token-stdin"],
                    ["machine", "add", "token=abc", "10.0.0.2", "--yes", "--token-stdin"], ["machine", "add", "Box", "--yes", "--token-stdin"]] {
            do { _ = try ControlRequest.parse(bad); fatalError("accepted \(bad)") }
            catch let error as ControlFailure { precondition(error.exit == 2, "\(bad)") }
        }
        let piped = try ControlRequest.readToken(["machine", "add", "--token-stdin"], stdin: { Data((token + "\n").utf8) })
        precondition(piped == token)
        do { _ = try ControlRequest.readToken(["--token-stdin"], stdin: { Data("not a token".utf8) }); fatalError("bad token read") }
        catch let error as ControlFailure { precondition(error == .invalidToken && !error.message.contains("not a token")) }
        precondition(entry("machine")?["secrets"] == .bool(true) && entry("machine")?["confirmation"] == .bool(true)
                     && entry("machine")?["mutation"] == .bool(true), "catalogue: machine")
        precondition(help.contains("machine add <name> <address>"), "help names machine")
        print("Control protocol tests passed")
    }

    /// #31: `secret <id> set|remove <NAME> --yes`, the editor's Keychain field.
    /// The value is never argv; without --yes it is refused locally (exit 4)
    /// before anything is read or sent; a wire peer cannot smuggle a value in.
    static func testSecretGrammar(_ entry: (String) -> [String: ControlValue]?) throws {
        let id = "org.example.worker"
        let value = "synthetic-value-never-printed"
        for action in ["set", "remove"] {
            let bare = try ControlRequest.parse(["secret", id, action, "BOT_TOKEN"])
            try bare.validate()
            guard let refused = bare.localReply() else { fatalError("secret \(action) without --yes reached the app") }
            precondition(!refused.ok && refused.error?.exit == 4 && refused.error?.code == "confirmation_required", "secret \(action) without --yes: exit 4")
            precondition(refused.error?.message.contains("check with the user first") == true && refused.error?.message.contains("Nothing was read or changed") == true,
                         "the secret refusal says to check with the user and that nothing was read")
            _ = try refused.validated(for: bare)
            var yes = try ControlRequest.parse(["secret", id, action, "BOT_TOKEN", "--yes"])
            precondition(yes.confirm == true && yes.action == action && yes.secretName == "BOT_TOKEN" && yes.secretValue == nil && yes.localReply() == nil,
                         "secret \(action) --yes goes on to read its value and ask the app")
            if action == "set" {
                do { try yes.validate(); fatalError("secret set without a value accepted") } catch {}
                yes.secretValue = value
            }
            try yes.validate()
            let wire = try JSONDecoder().decode(ControlRequest.self, from: JSONEncoder().encode(yes))
            try wire.validate()
            precondition(wire.secretValue == yes.secretValue, "the value survives the wire")
        }
        // The value is in no usage error, refusal or help text.
        precondition(!ControlRequest.help.contains(value) && ControlRequest.help.contains("secret <id> set <NAME> --yes")
                     && ControlRequest.help.contains("secret <id> remove <NAME> --yes") && ControlRequest.help.contains("stdin"), "--help names secret and stdin")
        precondition(ControlRequest.mutations.contains("secret") && ControlRequest.needsYes.contains("secret"), "secret is a mutation that needs --yes")
        precondition(entry("secret")?["secrets"] == .bool(true) && entry("secret")?["confirmation"] == .bool(true)
                     && entry("secret")?["arguments"] == .array([.string("id"), .string("set|remove"), .string("NAME")])
                     && entry("secret")?["options"] == .array([.string("--json"), .string("--help"), .string("--yes")]), "catalogue: secret")
        precondition(entry("trust")?["secrets"] == .bool(false), "catalogue: only secret takes secrets")
        let secretHelp = try ControlRequest.parse(["secret", "--help"])
        precondition(secretHelp.command == "help", "secret --help is help")
        // A name is an environment variable name (BOT_TOKEN is fine), never a value or a path. A value is never argv.
        for name in ["BOT_TOKEN", "_x", "a1", String(repeating: "A", count: 64)] {
            precondition((try? ControlRequest.parse(["secret", id, "set", name, "--yes"]))?.secretName == name, "\(name) is a valid secret name")
        }
        for bad in [["secret"], ["secret", id], ["secret", id, "set"], ["secret", id, "set", "BOT_TOKEN", "the-value"], ["secret", id, "set", "BOT_TOKEN", "--yes", "the-value"],
                    ["secret", id, "set", "BOT_TOKEN=the-value", "--yes"], ["secret", id, "set", "1BAD", "--yes"], ["secret", id, "set", "a-b", "--yes"],
                    ["secret", id, "set", "", "--yes"], ["secret", id, "set", String(repeating: "A", count: 65), "--yes"], ["secret", id, "get", "BOT_TOKEN", "--yes"],
                    ["secret", id, "show", "BOT_TOKEN", "--yes"], ["secret", "--yes", id, "set", "BOT_TOKEN"], ["secret", "/private/path", "set", "BOT_TOKEN", "--yes"],
                    ["secret", "org.example.secret-token", "set", "BOT_TOKEN", "--yes"], ["secret", id, "set", "BOT_TOKEN", "-y"]] {
            do { _ = try ControlRequest.parse(bad); fatalError("accepted \(bad)") }
            catch let error as ControlFailure { precondition(error.exit == 2 && !error.message.contains("the-value"), "\(bad) is a usage error that echoes nothing") }
        }
        // A socket peer cannot attach a value to anything but `secret set --yes`, or skip --yes.
        var noYes = try ControlRequest.parse(["secret", id, "set", "BOT_TOKEN"])
        noYes.secretValue = value
        do { try noYes.validate(); fatalError("a value without --yes accepted") } catch {}
        var onRemove = try ControlRequest.parse(["secret", id, "remove", "BOT_TOKEN", "--yes"])
        onRemove.secretValue = value
        do { try onRemove.validate(); fatalError("remove with a value accepted") } catch {}
        var onTrust = try ControlRequest.parse(["trust", id, "--yes"])
        onTrust.secretValue = value
        do { try onTrust.validate(); fatalError("trust with a value accepted") } catch {}
        var onStart = try ControlRequest.parse(["start", id])
        onStart.secretName = "BOT_TOKEN"
        do { try onStart.validate(); fatalError("start with a secret name accepted") } catch {}
        for bad in ["", "two\nlines", "tab\there", String(repeating: "x", count: ControlRequest.secretValueLimit + 1), "nul\0byte"] {
            var request = try ControlRequest.parse(["secret", id, "set", "BOT_TOKEN", "--yes"])
            request.secretValue = bad
            do { try request.validate(); fatalError("an unusable value was accepted") } catch {}
        }
        var longest = try ControlRequest.parse(["secret", id, "set", "BOT_TOKEN", "--yes"])
        longest.secretValue = String(repeating: "x", count: ControlRequest.secretValueLimit)
        try longest.validate()
        // The largest value, JSON-escaped, still fits one request.
        longest.secretValue = String(repeating: "\"", count: ControlRequest.secretValueLimit)
        let largest = try JSONEncoder().encode(longest)
        precondition(largest.count < 8 * 1024, "the largest value fits the request limit")
        // The read-only snapshot answers a secret request with an error: only the app's mutation path handles it.
        let secretAtSnapshot = try ControlRequest.parse(["secret", id, "set", "BOT_TOKEN", "--yes"])
        let atApp = ControlSnapshot(services: []).reply(secretAtSnapshot)
        precondition(!atApp.ok, "the read-only snapshot never handles a secret")
    }

    /// #31 grammar: trust/untrust need --yes (refused locally, exit 4, before
    /// anything is sent), edit, quit, cli and every Settings control.
    static func testTrustCLIEditSettingsQuit(_ entry: (String) -> [String: ControlValue]?) throws {
        let warning = "this lets the tool start and stop this service: check with the user first"
        for command in ["trust", "untrust"] {
            let bare = try ControlRequest.parse([command, "org.example.worker"])
            try bare.validate()
            guard let refused = bare.localReply() else { fatalError("\(command) without --yes reached the app") }
            precondition(!refused.ok && refused.error?.exit == 4 && refused.error?.code == "confirmation_required", "\(command) without --yes: exit 4")
            precondition(refused.error?.message.contains("check with the user first") == true, "\(command) refusal names the check")
            _ = try refused.validated(for: bare)
            let yes = try ControlRequest.parse([command, "org.example.worker", "--yes"])
            try yes.validate()
            precondition(yes.confirm == true && yes.id == "org.example.worker" && yes.localReply() == nil, "\(command) --yes goes to the app")
            let wire = try JSONDecoder().decode(ControlRequest.self, from: JSONEncoder().encode(yes))
            try wire.validate()
            precondition(ControlRequest.mutations.contains(command), "\(command) is a mutation (always JSON)")
            precondition(entry(command)?["confirmation"] == .bool(true) && entry(command)?["options"] == .array([.string("--json"), .string("--help"), .string("--yes")]),
                         "catalogue: \(command) needs --yes")
            // `trust --help` is help (offline), which carries the warning.
            let help = try ControlRequest.parse([command, "--help"])
            precondition(help.command == "help", "\(command) --help is help")
        }
        let trustRefusal = try ControlRequest.parse(["trust", "org.example.worker"]).localReply()
        precondition(trustRefusal?.error?.message.contains(warning) == true, "the trust refusal carries the #31 warning")
        precondition(ControlRequest.help.contains(warning) && ControlRequest.help.contains("trust <id> --yes")
                     && ControlRequest.help.contains("untrust <id> --yes"), "--help carries trust, untrust and the warning")
        for bad in [["trust"], ["trust", "org.example.worker", "--confirm"], ["trust", "org.example.worker", "-y"], ["trust", "org.example.worker", "--yes", "x"],
                    ["trust", "/private/path", "--yes"], ["untrust", "org.example.secret-token", "--yes"], ["trust", "--yes", "org.example.worker"],
                    ["edit", "org.example.worker"], ["edit", "org.example.worker", "-x"], ["edit", "/private/path", "/fixture/m.json"],
                    ["edit", "org.example.worker", "/fixture/m.json", "extra"], ["quit", "now"], ["cli", "frobnicate"], ["cli", "install", "x"],
                    ["settings", "theme"], ["settings", "show-in-dock", "yes"], ["settings", "launch-at-login", "true"], ["settings", "colour", "on"]] {
            do { _ = try ControlRequest.parse(bad); fatalError("accepted \(bad)") }
            catch let error as ControlFailure { precondition(error.exit == 2, "\(bad) is a usage error") }
        }
        // A socket peer cannot attach --yes to another command, or a path to trust.
        var forgedYes = try ControlRequest.parse(["start", "org.example.worker"])
        forgedYes.confirm = true
        do { try forgedYes.validate(); fatalError("start with confirm accepted") } catch {}
        var forgedTrust = try ControlRequest.parse(["trust", "org.example.worker", "--yes"])
        forgedTrust.path = "/fixture/m.json"
        do { try forgedTrust.validate(); fatalError("trust with a path accepted") } catch {}
        var forgedCLI = try ControlRequest.parse(["status"])
        forgedCLI.action = "install"
        do { try forgedCLI.validate(); fatalError("status with a cli action accepted") } catch {}

        let edit = try ControlRequest.parse(["edit", "org.example.worker", "/fixture/./m.json"])
        try edit.validate()
        precondition(edit.id == "org.example.worker" && edit.path == "/fixture/m.json" && ControlRequest.mutations.contains("edit"), "edit fields")
        try JSONDecoder().decode(ControlRequest.self, from: JSONEncoder().encode(edit)).validate()
        precondition(entry("edit")?["arguments"] == .array([.string("id"), .string("manifest-file")]), "catalogue: edit")

        let quit = try ControlRequest.parse(["quit"])
        try quit.validate()
        precondition(quit.localReply() == nil && !ControlRequest.mutations.contains("quit") && !ControlRequest.offline.contains("quit"), "quit asks the app")

        let plainCLI = try ControlRequest.parse(["cli"])
        precondition(plainCLI.action == "status", "cli means cli status")
        for action in ControlRequest.cliActions {
            let cli = try ControlRequest.parse(["cli", action])
            try cli.validate()
            precondition(cli.action == action && cli.localReply() == nil, "cli \(action) runs in the CLI")
        }
        precondition(ControlRequest.offline.contains("cli") && entry("cli")?["offline"] == .bool(true), "cli works without the app")
        // The app answers a `cli` request it should never get with a usage error.
        let cliAtApp = ControlSnapshot(services: []).reply(try ControlRequest.parse(["cli", "install"]))
        precondition(!cliAtApp.ok && cliAtApp.error?.exit == 2, "the app never runs cli")

        precondition(ControlRequest.settingValues.map(\.name) == ["auto-refresh", "theme", "accent", "crt-sweep", "menu-bar-icon-colour",
                                                                  "show-in-dock", "show-in-menu-bar", "show-system", "launch-at-login"],
                     "every Settings control is a setting")
        for (name, values) in ControlRequest.settingValues {
            for value in values {
                let request = try ControlRequest.parse(["settings", name, value])
                try request.validate()
                precondition(request.setting == name && request.value == value, "settings \(name) \(value)")
                precondition(ControlRequest.help.contains(name), "--help names \(name)")
            }
        }
        precondition(ControlRequest.settingKey("auto-refresh") == "autoRefresh" && ControlRequest.settingKey("menu-bar-icon-colour") == "menuBarIconColour"
                     && ControlRequest.settingKey("theme") == "theme", "setting keys")
        for name in ["cli", "quit", "trust", "untrust", "edit"] { precondition(ControlRequest.commands.contains(name), "\(name) is a command") }
    }

    /// #31: `control <id> on` grants control, so it needs --yes like trust:
    /// without it the CLI refuses locally (exit 4, `confirmation_required`,
    /// "this grants control: check with the user first"), and so does the
    /// app for a socket request. `--confirm` is gone; `off` needs nothing.
    static func testControlOnNeedsYes(_ entry: (String) -> [String: ControlValue]?) throws {
        let id = "org.example.worker"
        let bare = try ControlRequest.parse(["control", id, "on"])
        try bare.validate()
        precondition(bare.allowControl == true && bare.confirm == nil && bare.lacksYes, "control on without --yes parses, lacking --yes")
        guard let refused = bare.localReply() else { fatalError("control on without --yes reached the app") }
        precondition(!refused.ok && refused.error?.exit == 4 && refused.error?.code == "confirmation_required", "control on without --yes: exit 4")
        precondition(refused.error?.message.contains("this grants control: check with the user first") == true, "the refusal says it grants control")
        precondition(refused.error?.message.contains("--yes") == true && refused.error?.message.contains("--confirm") == false, "the refusal names --yes only")
        _ = try refused.validated(for: bare)
        // Over the wire the same request is refused by the app's handler too
        // (`mutationReply` checks `lacksYes` first); the wire form keeps it.
        let bareWire = try JSONDecoder().decode(ControlRequest.self, from: JSONEncoder().encode(bare))
        try bareWire.validate()
        precondition(bareWire.lacksYes, "a socket control on without --yes still lacks --yes")

        let yes = try ControlRequest.parse(["control", id, "on", "--yes"])
        try yes.validate()
        precondition(yes.allowControl == true && yes.confirm == true && !yes.lacksYes && yes.localReply() == nil, "control on --yes goes to the app")
        try JSONDecoder().decode(ControlRequest.self, from: JSONEncoder().encode(yes)).validate()

        let off = try ControlRequest.parse(["control", id, "off"])
        try off.validate()
        precondition(off.allowControl == false && off.confirm == nil && !off.lacksYes && off.localReply() == nil, "control off needs no --yes")
        try JSONDecoder().decode(ControlRequest.self, from: JSONEncoder().encode(off)).validate()

        for bad in [["control", id, "on", "--confirm"], ["control", id, "--confirm"], ["control", id, "off", "--yes"],
                    ["control", id, "off", "--confirm"], ["control", id, "on", "--yes", "--yes"], ["control", id, "--yes", "on"],
                    ["control", id, "on", "-y"], ["control", id], ["control", "/private/path", "on", "--yes"], ["control", id, "maybe"]] {
            do { _ = try ControlRequest.parse(bad); fatalError("accepted \(bad)") }
            catch let error as ControlFailure { precondition(error.exit == 2, "\(bad) is a usage error") }
        }
        // A socket peer cannot attach --yes to `off`, or drop allowControl.
        var forgedOff = try ControlRequest.parse(["control", id, "off"])
        forgedOff.confirm = true
        do { try forgedOff.validate(); fatalError("control off with confirm accepted") } catch {}
        var forgedNone = try ControlRequest.parse(["control", id, "on", "--yes"])
        forgedNone.allowControl = nil
        do { try forgedNone.validate(); fatalError("control without on/off accepted") } catch {}

        precondition(entry("control")?["confirmation"] == .bool(true)
                     && entry("control")?["options"] == .array([.string("--json"), .string("--help"), .string("--yes")]), "catalogue: control needs --yes")
        precondition(ControlRequest.help.contains("control <id> on --yes") && ControlRequest.help.contains("this grants control: check with the user first")
                     && !ControlRequest.help.contains("--confirm"), "--help: control on --yes and the warning, no --confirm")
    }
}

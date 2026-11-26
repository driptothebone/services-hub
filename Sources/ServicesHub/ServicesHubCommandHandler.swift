import Foundation

@MainActor
extension ServicesAppState {
    /// `scanned`: results of a scan the socket worker just ran OFF the main
    /// actor (a scan spawns lsof/launchctl); nil re-reports the last scan.
    func controlReply(_ request: ControlRequest, scanned: [DiscoveredService]? = nil) -> ControlEnvelope {
        do { try request.validate() }
        catch { return .failure(request.command, error as? ControlFailure ?? .malformed) }
        if request.command == "open" {
            openMainWindow?()
            return .success(request.command, .object(["opened": .bool(true)]))
        }
        if request.command == "quit" {
            // The menu's Quit, after this reply is on its way. Services keep running.
            guard let quitApp else { return .failure(request.command, .notRunning) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { quitApp() }
            return .success(request.command, .object(["quitting": .bool(true), "processAction": .string("none")]))
        }
        if ControlRequest.mutations.contains(request.command) { return mutationReply(request) }
        if request.command == "scan" { return scanReply(request, scanned: scanned) }
        if request.command == "refresh" { return refreshReply(request, scanned: scanned) }
        // CLI reads may arrive before filesystem notifications. Update the
        // inventory without starting health checks.
        if request.command == "list" || request.command == "show" { refreshManifestFiles() }
        // A bounded reply even with an unusually large in-memory inventory.
        guard managed.count <= 2000 else { return .failure(request.command, .tooLarge) }
        let entries = automaticEntries
        let sectionOf = Dictionary(entries.map { ($0.ref, $0) }, uniquingKeysWith: { first, _ in first })
        let rows = managed.map { state -> ControlServiceSnapshot in
            let kind: String
            switch state.kind { case .server: kind = "server"; case .daemon: kind = "daemon" }
            let pending: String?
            switch state.control.requestedAction { case .start: pending = "start"; case .stop: pending = "stop"; case nil: pending = nil }
            return ControlServiceSnapshot(
                id: ControlRequest.safeID(state.id) ? state.id : nil,
                mode: state.mode.rawValue, kind: kind, trusted: state.trusted,
                wanted: state.mode == .supervised ? state.wanted : nil,
                running: state.running, fault: state.fault != nil, pending: pending,
                observedAt: lastObservedAt(state.generation), controlAllowed: state.canControl, portInUseByOther: state.portInUseByOther,
                name: state.exportedName, hidden: state.hidden, controlChannel: state.controlChannel,
                section: sectionOf[.item(state.id)]?.section.rawValue, favorite: sectionOf[.item(state.id)]?.favorite ?? false
            )
        }
        var snapshot = ControlSnapshot(services: rows)
        if request.command == "list" { snapshot.sections = automaticSections(entries) }
        if request.command == "list" { snapshot.lastScanAt = lastScanAt }
        if request.command == "list" { snapshot.myList = myListValue() }
        return snapshot.reply(request)
    }

    /// One row of a view: a list item (`id`) or a scan result (`key`).
    private func entryValue(_ entry: AutomaticEntry, manual: Bool = false) -> ControlValue {
        func label(_ value: String) -> ControlValue { ControlSafety.safeLabel(value) ? .string(value) : .null }
        var fields: [String: ControlValue] = ["name": label(entry.name), "section": .string(entry.section.rawValue),
                                              "pageURL": entry.pageURL.map(ControlValue.string) ?? .null]
        switch entry.ref {
        case .item(let id):
            fields["kind"] = .string("item")
            fields["id"] = ControlRequest.safeID(id) ? .string(id) : .null
        case .scan(let key):
            fields["kind"] = .string("scan")
            fields["key"] = ControlRequest.safeID(key) ? .string(key) : .null
        }
        if manual { fields["missing"] = .bool(entry.missing) }
        return .object(fields)
    }

    /// The automatic view as the app shows it (#28): Favorites first, then
    /// each section; hidden rows left out. System is collapsed in the app and
    /// reported here by count only (`scan --system` lists those rows).
    private func automaticSections(_ entries: [AutomaticEntry]) -> ControlValue {
        .array(AutomaticLayout.groups(entries, showHidden: false).map { group in
            let rows: [ControlValue] = group.section == .system ? [] : group.entries.map { entryValue($0) }
            return .object(["section": .string(group.section?.rawValue ?? "favorites"),
                            "count": .int(group.entries.count), "rows": .array(rows)])
        })
    }

    /// Manual mode as the app shows it (#28 phase 2): the mode, the list
    /// file's state, the folders in order and the manual view's groups
    /// (Favorites, each folder, then the automatic sections of unfiled picks;
    /// hidden rows left out). A picked System row is listed: it was picked.
    private func myListValue() -> ControlValue {
        func label(_ value: String) -> ControlValue { ControlSafety.safeLabel(value) ? .string(value) : .null }
        let groups = ManualLayout.groups(manualEntries, folders: myList.folders, showHidden: false)
        return .object([
            "mode": .string(viewMode.rawValue),
            "listFile": .string(myListRefused ? "refused" : myListStore.load() == .absent ? "absent" : "ok"),
            "folders": .array(myList.folders.map(label)),
            "picks": .int(myList.picks.count),
            "sections": .array(groups.map { group in
                .object(["section": .string(group.folder != nil ? "folder" : group.section?.rawValue ?? "favorites"),
                         "folder": group.folder.map(label) ?? .null,
                         "count": .int(group.entries.count),
                         "rows": .array(group.entries.map { entryValue($0, manual: true) })])
            }),
        ])
    }

    /// Read-only. Default view = the sheet's: no system, hidden or
    /// already-added rows; `--system`, `--hidden`, `--all` widen it.
    private func scanReply(_ request: ControlRequest, scanned: [DiscoveredService]?) -> ControlEnvelope {
        if let scanned { applyScan(scanned) }
        let options = Set(request.options ?? [])
        let all = options.contains("--all")
        let rows = curatedDiscovery
        let shown = DiscoveryCuration.visible(rows, showSystem: all || options.contains("--system"),
                                              showHidden: all || options.contains("--hidden"), showInList: all)
        // In my list: the row, or the item it is shown as (#28 phase 2).
        let picked = pickedScanKeys
        let values: [ControlValue] = shown.compactMap { row in
            let item = row.item
            guard ControlRequest.safeID(item.id) else { return nil }
            func label(_ value: String?) -> ControlValue { value.flatMap { ControlSafety.safeLabel($0) ? .string($0) : nil } ?? .null }
            return .object([
                "key": .string(item.id), "name": label(row.displayName), "suggestedName": label(item.name),
                "renamed": .bool(row.renamed), "hidden": .bool(row.hidden), "inList": .bool(row.inList),
                "group": .string(item.group.rawValue), "system": .bool(item.system),
                "ports": .array(item.endpoints.map { .object(["proto": .string($0.proto), "address": .string($0.address), "port": .int($0.port)]) }),
                "pid": item.pid.map(ControlValue.int) ?? .null,
                "process": label(item.process), "app": label(item.app), "launchdLabel": label(item.launchdLabel),
                "addable": .bool(!row.inList && DiscoveryCuration.manifest(for: item, name: row.displayName) != nil),
                "section": .string(item.section.rawValue), "favorite": .bool(row.favorite),
                "pageURL": item.pageURL.map(ControlValue.string) ?? .null,
                "picked": .bool(picked.contains(item.id)),
            ])
        }
        return .success(request.command, .object([
            "results": .array(values),
            "counts": .object(["total": .int(rows.count), "shown": .int(values.count),
                               "system": .int(rows.filter(\.item.system).count),
                               "hidden": .int(rows.filter(\.hidden).count),
                               "inList": .int(rows.filter(\.inList).count)]),
            "scannedAt": .string(ISO8601DateFormatter().string(from: Date())),
            "fresh": .bool(scanned != nil),
        ]))
    }

    /// A manifest id first (exact enabled match), else a key from the last scan.
    private func curationTarget(_ value: String) -> CurationTarget? {
        if managed.contains(where: { $0.id == value }) { return .item(value) }
        if discoveryResults.contains(where: { $0.id == value }) { return .scan(value) }
        return nil
    }

    private func mutationReply(_ request: ControlRequest) -> ControlEnvelope {
        func fail(_ code: String, _ message: String, exit: Int32 = 5) -> ControlEnvelope {
            .failure(request.command, ControlFailure(code: code, message: message, exit: exit))
        }
        // trust/untrust/secret/control on without --yes: refused before
        // anything is looked up (#31).
        if request.lacksYes {
            return .failure(request.command, ControlRequest.confirmationRequired(request.command))
        }
        if request.command == "add", let key = request.key {
            do {
                let id = try addFromScan(key, trust: false)
                let channel = managed.first { $0.id == id }?.manifest.controlChannel ?? "none"
                return .success(request.command, .object([
                    "id": ControlRequest.safeID(id) ? .string(id) : .null,
                    "trusted": .bool(false), "controlAllowed": .bool(false), "controlChannel": .string(channel),
                    "humanStep": .string(channel == "none"
                        ? "Watched read-only. It has no control channel."
                        : "Watched read-only. To manage it, review and trust it in Services Hub, then opt in with control <id> on --yes.")
                ]))
            } catch ScanAddError.unknownKey {
                return fail("not_found", "No scan result with that key. Run scan first.", exit: 6)
            } catch {
                return fail("import_refused", "Scan result already in the list or has nothing to watch; nothing written.")
            }
        }
        if ["mode", "pick", "unpick", "folder", "move"].contains(request.command) { return myListReply(request) }
        if request.command == "machine" { return machineReply(request) }
        if request.command == "settings" {
            if let setting = request.setting, let value = request.value {
                guard applySetting(setting, value) else { return .failure(request.command, .usage) }
            }
            var values: [String: ControlValue] = ["processAction": .string("none")]
            for (name, _) in ControlRequest.settingValues {
                values[ControlRequest.settingKey(name)] = settingValue(name).map(ControlValue.string) ?? .null
            }
            if loginItemNeedsApproval {
                values["humanStep"] = .string("Approve Services Hub in System Settings › General › Login Items to finish launch at login.")
            }
            return .success(request.command, .object(values))
        }
        if ["hide", "unhide", "rename", "favorite", "unfavorite"].contains(request.command) {
            reloadManaged()
            guard let target = curationTarget(request.id!) else {
                return fail("not_found", "No enabled service or recent scan result with that identifier. Run scan first.", exit: 6)
            }
            if request.command == "rename" {
                guard rename(target, to: request.clear == true ? nil : request.name) else { return .failure(request.command, .usage) }
                return .success(request.command, .object([
                    "target": .string(target.kind.rawValue), "renamed": .bool(request.clear != true),
                    "name": request.name.map(ControlValue.string) ?? .null, "processAction": .string("none")]))
            }
            if request.command == "favorite" || request.command == "unfavorite" {
                // A scan key shown as a list item stars that item.
                let shown = DiscoveryCuration.favoriteTarget(target, discovery: discoveryResults, manifests: managed.map(\.manifest))
                setFavorite(target, request.command == "favorite")
                return .success(request.command, .object([
                    "target": .string(shown.kind.rawValue), "favorite": .bool(request.command == "favorite"),
                    "processAction": .string("none")]))
            }
            setHidden(target, request.command == "hide")
            return .success(request.command, .object([
                "target": .string(target.kind.rawValue), "hidden": .bool(request.command == "hide"),
                "processAction": .string("none")]))
        }
        if ["add", "import"].contains(request.command) {
            do {
                let id = try importForAgent(at: request.path!)
                return .success(request.command, .object([
                    "id": ControlRequest.safeID(id) ? .string(id) : .null,
                    "trusted": .bool(false), "controlAllowed": .bool(false),
                    "humanStep": .string("Review and trust in Services Hub. Control is a separate explicit opt-in.")
                ]))
            } catch {
                return fail("import_refused", "Manifest unreadable, invalid or already present; nothing replaced.")
            }
        }
        reloadManaged()
        guard let row = managed.first(where: { $0.id == request.id }) else {
            return fail("not_found", "No enabled service with that public identifier.", exit: 6)
        }
        switch request.command {
        case "trust":
            // The Trust button's rule: only an item with a control channel has
            // anything to trust (observe-only rows show no button).
            guard row.manifest.hasControlChannel else {
                return fail("nothing_to_trust", "Observe-only item: it has no control channel, so there is nothing to trust.")
            }
            guard let outcome = trustManaged(row.generation) else {
                return fail("stale_generation", "Item changed; reload and retry.")
            }
            let current = managed.first { $0.generation == row.generation }
            return .success(request.command, .object([
                "trusted": .bool(true), "controlAllowed": .bool(current?.controlAllowed ?? false),
                "processAction": .string(outcome == .trustedAndStarting ? "start_requested" : "none"),
                "humanStep": .string("Trusted this exact manifest. Control is a separate opt-in: control <id> on --yes, only with the user's OK.")
            ]))
        case "untrust":
            untrustManaged(row.generation)
            return .success(request.command, .object(["trusted": .bool(false), "controlAllowed": .bool(false),
                                                      "processAction": .string("none")]))
        case "edit":
            do {
                try editForAgent(row.generation, at: request.path!)
            } catch AgentEditError.otherID {
                return fail("import_refused", "The manifest has another id; add it as a new item instead. Nothing replaced.")
            } catch {
                return fail("import_refused", "Manifest unreadable, invalid or changed meanwhile; nothing replaced.")
            }
            return .success(request.command, .object([
                "trusted": .bool(false), "controlAllowed": .bool(false), "processAction": .string("none"),
                "humanStep": .string("Saved as a new generation, untrusted and not opted in. Review it, then trust <id> --yes and control <id> on --yes only with the user's OK.")
            ]))
        case "secret":
            // The value was checked by `validate()`; it is passed on and never
            // echoed, logged or part of any reply below.
            let storing = request.action == "set"
            let changed: Bool
            do {
                changed = try secretForAgent(row.generation, name: request.secretName!, value: storing ? request.secretValue : nil)
            } catch AgentSecretError.keychain {
                return fail("secret_refused", "The login keychain refused the change; the previous value is kept. Nothing else was changed.")
            } catch {
                return fail("stale_generation", "Item changed; reload and retry. No secret was kept.")
            }
            let current = managed.first { $0.id == row.id }
            var values: [String: ControlValue] = [
                "name": .string(request.secretName!), "stored": .bool(storing),
                "manifestChanged": .bool(changed), "trusted": .bool(current?.trusted ?? false),
                "controlAllowed": .bool(current?.controlAllowed ?? false), "processAction": .string("none"),
            ]
            if changed {
                values["humanStep"] = .string("The manifest now \(storing ? "lists" : "no longer lists") this name, so it is a new generation: untrusted and not opted in. Review it, then trust <id> --yes and control <id> on --yes only with the user's OK.")
            }
            return .success(request.command, .object(values))
        case "remove":
            // Monitoring only. No lifecycle action or deferred Stop & Remove.
            guard ManifestStore.deleteManifest(ifMatching: row.generation) else {
                return fail("stale_generation", "Item changed; reload and retry.")
            }
            reloadManaged()
            return .success(request.command, .object(["removed": .bool(true), "processAction": .string("none")]))
        case "control":
            // `on` without --yes was refused above (exit 4).
            guard setControlAllowed(row.generation, allowed: request.allowControl!) else {
                return fail("control_refused", "Review and trust the current manifest in the app before opting in.")
            }
            return .success(request.command, .object(["controlAllowed": .bool(request.allowControl!), "processAction": .string("none")]))
        case "start", "stop":
            guard requestManaged(row.generation, start: request.command == "start") else {
                return fail("control_refused", "Current item must be trusted, explicitly opted in, and not busy.")
            }
            // Accepted is not completed: show/list expose subsequent observation.
            return .success(request.command, .object(["accepted": .bool(true), "completed": .bool(false)]))
        default: return .failure(request.command, .usage)
        }
    }

    /// `mode`, `pick`, `unpick`, `folder`, `move` (#28 phase 2). Display only:
    /// they change `my-list.json` and nothing else (no manifest, no process).
    private func myListReply(_ request: ControlRequest) -> ControlEnvelope {
        func fail(_ code: String, _ message: String, exit: Int32 = 5) -> ControlEnvelope {
            .failure(request.command, ControlFailure(code: code, message: message, exit: exit))
        }
        func label(_ value: String?) -> ControlValue { value.flatMap { ControlSafety.safeLabel($0) ? .string($0) : nil } ?? .null }
        func success(_ fields: [String: ControlValue]) -> ControlEnvelope {
            var result = fields
            result["mode"] = .string(viewMode.rawValue)
            result["folders"] = .array(myList.folders.map(label))
            result["processAction"] = .string("none")
            return .success(request.command, .object(result))
        }
        func failure(_ error: Error) -> ControlEnvelope {
            switch error as? MyListError {
            case .invalidName?: return .failure(request.command, .usage)
            case .folderExists?: return fail("folder_exists", "A folder with that name already exists; nothing changed.")
            case .noSuchFolder?: return fail("not_found", "No folder with that name.", exit: 6)
            case .folderNotEmpty?: return fail("folder_not_empty", "Only an empty folder can be deleted. Move its items out first; nothing changed.")
            case .notPicked?: return fail("not_found", "That row is not in your list.", exit: 6)
            case .tooMany?, .tooLarge?: return fail("limit_reached", "Your list has reached its size limit; nothing changed.")
            case .refused?: return fail("my_list_refused", "The list file in the services folder was not written by this version of Services Hub. It was left unchanged; move it away to start a new list.")
            case nil: return fail("my_list_unwritable", "Couldn't write your list; nothing changed.")
            }
        }
        reloadManaged()
        let notFound = fail("not_found", "No enabled service, recent scan result or picked row with that identifier. Run scan first.", exit: 6)
        do {
            switch request.command {
            case "mode":
                if let mode = request.value.flatMap(ViewMode.init(rawValue:)) {
                    try setViewMode(mode)
                } else {
                    loadMyList()
                }
                return success(["listFile": .string(myListRefused ? "refused" : myListStore.load() == .absent ? "absent" : "ok"),
                                "picks": .int(myList.picks.count)])
            case "pick":
                guard let target = curationTarget(request.id!) else { return notFound }
                let added = try pick(target)
                let kind: String
                switch shownRef(target) { case .item: kind = "item"; case .scan: kind = "scan" }
                return success(["picked": .bool(true), "added": .bool(added), "target": .string(kind)])
            case "unpick":
                guard let target = pickTarget(request.id!) else { return notFound }
                try unpick(target)
                return success(["picked": .bool(false)])
            case "move":
                guard let target = pickTarget(request.id!) else { return notFound }
                let folder = request.folder == ControlRequest.noFolder ? nil : request.folder
                try move(target, to: folder)
                return success(["folder": label(folder.flatMap(myList.folder(named:)))])
            case "folder":
                let name = request.folder!
                switch request.action {
                case "create":
                    let created = try changeMyList { try $0.createFolder(name) }
                    return success(["folder": label(created)])
                case "rename":
                    let renamed = try changeMyList { try $0.renameFolder(name, to: request.name!) }
                    return success(["folder": label(renamed)])
                case "delete":
                    try changeMyList { try $0.deleteFolder(name) }
                    return success(["deleted": .bool(true)])
                case "up", "down":
                    let moved = try changeMyList { try $0.moveFolder(name, by: request.action == "up" ? -1 : 1) }
                    return success(["moved": .bool(moved)])
                default: return .failure(request.command, .usage)
                }
            default: return .failure(request.command, .usage)
            }
        } catch {
            return failure(error)
        }
    }

    /// `machine list|add|remove` (#28 phase 3). `list` reports what the app
    /// last heard from each paired machine (it asks them on open, Refresh and
    /// the auto-refresh setting); a token is never part of any reply.
    private func machineReply(_ request: ControlRequest) -> ControlEnvelope {
        func fail(_ code: String, _ message: String, exit: Int32) -> ControlEnvelope {
            .failure(request.command, ControlFailure(code: code, message: message, exit: exit))
        }
        switch request.action {
        case "list":
            reloadMachines()
            return .success(request.command, .object(["machines": .array(remoteMachines.map(Self.machineValue))]))
        case "add":
            guard let name = request.name, let address = request.address, let port = request.port, let token = request.token else {
                return .failure(request.command, .usage)
            }
            do {
                let machine = try addMachine(name: name, address: address, port: port, token: token)
                return .success(request.command, .object(["machine": Self.machineValue(RemoteMachineState(machine: machine)),
                                                          "processAction": .string("none")]))
            } catch let failure as MachineStore.Failure {
                switch failure {
                case .invalidAddress: return fail("invalid_address", "The address must be an IP literal on the loopback, the local network or Tailscale.", exit: 2)
                case .invalidName: return fail("invalid_name", "The name must be one plain line of at most 64 characters, starting with a letter.", exit: 2)
                case .duplicate: return fail("duplicate", "A machine with that name is already paired.", exit: 5)
                case .tooMany: return fail("too_many", "At most 32 machines can be paired.", exit: 5)
                default: return fail("store_refused", "The machines file is unreadable or not private; nothing written.", exit: 5)
                }
            } catch {
                return fail("store_refused", "The machines file is unreadable or not private; nothing written.", exit: 5)
            }
        case "remove":
            do {
                let removed = try removeMachine(request.id ?? "")
                return .success(request.command, .object(["removed": .bool(true), "id": .string(removed.id)]))
            } catch MachineStore.Failure.notFound {
                return fail("not_found", "No paired machine with that id.", exit: 6)
            } catch {
                return fail("store_refused", "The machines file is unreadable or not private; nothing written.", exit: 5)
            }
        default:
            return .failure(request.command, .usage)
        }
    }

    /// One paired machine: where, its status, when it last answered, and its
    /// sections (the same shape as `list`'s), read-only.
    static func machineValue(_ state: RemoteMachineState) -> ControlValue {
        func label(_ value: String) -> ControlValue { ControlSafety.safeLabel(value) ? .string(value) : .null }
        let sections: ControlValue = state.status == .reachable ? .array(state.groups.map { group in
            let rows: [ControlValue] = group.section == .system ? [] : group.entries.compactMap { entry in
                guard case .scan(let key) = entry.ref else { return nil }
                return .object(["kind": .string("scan"), "key": ControlRequest.safeID(key) ? .string(key) : .null,
                                "name": label(entry.name), "section": .string(entry.section.rawValue),
                                "pageURL": entry.pageURL.map(ControlValue.string) ?? .null])
            }
            return .object(["section": .string(group.section?.rawValue ?? "favorites"),
                            "count": .int(group.entries.count), "rows": .array(rows)])
        }) : .null
        return .object([
            "id": ControlRequest.safeID(state.machine.id) ? .string(state.machine.id) : .null,
            "name": label(state.machine.name), "address": .string(state.machine.address), "port": .int(state.machine.port),
            "status": .string(state.status.rawValue),
            "lastSeen": state.lastSeen.map { .string(ISO8601DateFormatter().string(from: $0)) } ?? .null,
            "platform": state.platform.map(ControlValue.string) ?? .null,
            "sections": sections,
        ])
    }

    /// `refresh`: an explicit request, not a snapshot read. The worker's fresh
    /// scan plus a status check of every item (results show up in later
    /// `list`/`show` replies).
    private func refreshReply(_ request: ControlRequest, scanned: [DiscoveredService]?) -> ControlEnvelope {
        if let scanned { applyScan(scanned) }
        refreshStatus()
        refreshMachines()
        return .success(request.command, .object([
            "scanned": .bool(scanned != nil), "results": .int(discoveryResults.count),
            "scannedAt": lastScanAt.map { .string(ISO8601DateFormatter().string(from: $0)) } ?? .null,
            "statusCheck": .string("requested"),
        ]))
    }
}

@MainActor
enum ServicesHubCommandHandler {
    static func start(state: ServicesAppState) -> ControlSocketServer? {
        let bridge = ControlMainActorBridge()
        // A scan spawns bounded lsof/launchctl helpers: run it on the socket
        // worker, then hand only the results to the main actor.
        var scanner = state.discoveryScanner
        scanner.timeout = 0.6
        if scanner.pageProbeTimeout != nil { scanner.pageProbeTimeout = WebPageProbe.cliTimeout }
        let server = ControlSocketServer(path: Paths.controlSocket) { [weak state] request in
            let scanned = ["scan", "refresh"].contains(request.command) ? scanner.scan() : nil
            return bridge.answer(request) { [weak state] in
                state?.controlReply(request, scanned: scanned) ?? .failure(request.command, .notRunning)
            }
        }
        do { try server.start(); return server }
        catch {
            // Never log errno descriptions or the override path.
            state.logDiagnostic("Control socket unavailable; ownership or setup refused.")
            return nil
        }
    }
}

import Foundation

// #28 phase 2: manual mode with the owner's folders. Pure: the list model,
// the manual layout and the file store in a scratch folder this test owns.
// No scan, app, manifest or live config is touched.
@main
struct MyListTests {
    static var failures: [String] = []
    static var checks = 0
    /// A condition that throws counts as failed.
    static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) {
        checks += 1
        if (try? condition()) != true { failures.append(message) }
    }

    static func scratch() -> String {
        let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        let path = (base as NSString).appendingPathComponent("services-hub-my-list-tests-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return path
    }

    static func entry(_ ref: AutomaticEntry.Ref, _ name: String, _ section: ServiceSection,
                      favorite: Bool = false, hidden: Bool = false) -> AutomaticEntry {
        AutomaticEntry(ref: ref, name: name, section: section, favorite: favorite, hidden: hidden)
    }

    static func modelRules() throws {
        var list = MyList()
        expect(list.mode == .automatic && list.folders.isEmpty && list.picks.isEmpty, "a new list is automatic and empty")

        // Folders: create, unique without regard to case, reserved word, bad names.
        expect(try list.createFolder("  TOOLS ") == "TOOLS", "folder names are trimmed")
        expect((try? list.createFolder("tools")) == nil, "folder names are unique without regard to case")
        for bad in ["", "   ", "auto", "AUTO", String(repeating: "x", count: 65), "line\nbreak", "token=abc", "ghp_abcdef"] {
            do { try list.createFolder(bad); expect(false, "folder name \(bad.debugDescription) is refused") }
            catch { expect(error as? MyListError == .invalidName, "folder name \(bad.debugDescription) is an invalid name") }
        }
        try list.createFolder("Home")
        try list.createFolder("Lab")
        expect(list.folders == ["TOOLS", "Home", "Lab"], "folders keep their creation order")

        // Picks: scan rows and list items; picking twice changes nothing.
        expect(try list.pick(.scan("port-8080-node"), name: "Tools web", section: .dashboards), "a scan row is picked")
        expect(try list.pick(.item("org.example.gateway")), "a list item is picked")
        expect(try list.pick(.scan("port-8080-node")) == false && list.picks.count == 2, "picking again changes nothing")
        expect((try? list.pick(.scan("port-9-x"), folder: "Nope")) == nil && list.picks.count == 2, "a pick into an unknown folder is refused")
        expect(try list.pick(.scan("job-org-example-bot"), folder: "tools") && list.picks.last?.folder == "TOOLS",
               "a pick may go straight into a folder (case-insensitive name)")

        // Moving between folders and back to the automatic section.
        try list.move(.scan("port-8080-node"), to: "TOOLS")
        expect(list.picks[0].folder == "TOOLS", "move into a folder")
        try list.move(.scan("port-8080-node"), to: "Home")
        expect(list.picks[0].folder == "Home", "move between folders")
        try list.move(.scan("port-8080-node"), to: nil)
        expect(list.picks[0].folder == nil, "move back to its automatic section")
        do { try list.move(.scan("port-8080-node"), to: "Nope"); expect(false, "move to an unknown folder") }
        catch { expect(error as? MyListError == .noSuchFolder, "move to an unknown folder is refused") }
        do { try list.move(.scan("never-picked"), to: "Home"); expect(false, "move of an unpicked row") }
        catch { expect(error as? MyListError == .notPicked, "only a picked row can be moved") }

        // Deleting: only an empty folder.
        do { try list.deleteFolder("TOOLS"); expect(false, "deleting a non-empty folder") }
        catch { expect(error as? MyListError == .folderNotEmpty, "a folder with items is never deleted") }
        expect(list.folders.contains("TOOLS") && list.picks.count == 3, "the refused delete changed nothing")
        try list.deleteFolder("lab")
        expect(list.folders == ["TOOLS", "Home"], "an empty folder is deleted")
        do { try list.deleteFolder("Lab"); expect(false, "deleting twice") }
        catch { expect(error as? MyListError == .noSuchFolder, "a deleted folder is gone") }

        // Rename carries the items; case-only rename; clash refused.
        try list.renameFolder("TOOLS", to: "Tools stack")
        expect(list.folders == ["Tools stack", "Home"] && list.picks[2].folder == "Tools stack", "rename keeps the items in it")
        try list.renameFolder("tools STACK", to: "TOOLS STACK")
        expect(list.folders[0] == "TOOLS STACK", "a case-only rename is allowed")
        do { try list.renameFolder("Home", to: "tools stack"); expect(false, "rename onto another folder") }
        catch { expect(error as? MyListError == .folderExists, "rename onto another folder's name is refused") }
        do { try list.renameFolder("Home", to: "Auto"); expect(false, "rename to auto") }
        catch { expect(error as? MyListError == .invalidName, "rename to the reserved word is refused") }

        // Reorder: up/down.
        try list.createFolder("Lab")
        expect(try list.moveFolder("Lab", by: -1) && list.folders == ["TOOLS STACK", "Lab", "Home"], "move a folder up")
        expect(try list.moveFolder("TOOLS STACK", by: -1) == false, "the top folder cannot go higher")
        expect(try list.moveFolder("Home", by: 1) == false, "the bottom folder cannot go lower")
        expect(try list.moveFolder("TOOLS STACK", by: 1) && list.folders == ["Lab", "TOOLS STACK", "Home"], "move a folder down")
        do { try list.moveFolder("Nope", by: 1); expect(false, "move an unknown folder") }
        catch { expect(error as? MyListError == .noSuchFolder, "moving an unknown folder is refused") }

        // Unpick; replace (Add from scan made an item of a picked row).
        try list.unpick(.item("org.example.gateway"))
        expect(!list.isPicked(.item("org.example.gateway")), "unpick")
        do { try list.unpick(.item("org.example.gateway")); expect(false, "unpick twice") }
        catch { expect(error as? MyListError == .notPicked, "unpicking an unpicked row is refused") }
        try list.move(.scan("job-org-example-bot"), to: "Home")
        list.replace(.scan("job-org-example-bot"), with: .item("scan.job-org-example-bot"))
        expect(list.isPicked(.item("scan.job-org-example-bot")) && !list.isPicked(.scan("job-org-example-bot"))
               && list.picks.first { $0.ref == "item:scan.job-org-example-bot" }?.folder == "Home",
               "Add from scan: the pick and its folder move to the new item")

        // Mode switch keeps both lists: picks and folders are untouched.
        let before = (list.folders, list.picks)
        list.mode = .manual
        list.mode = .automatic
        list.mode = .manual
        expect(list.folders == before.0 && list.picks == before.1, "switching modes keeps folders and picks")
        expect(list.isValid, "the list is valid")

        // Seeding: today's manifests become picks without a folder.
        let seeded = MyList.seeded(itemIDs: ["a.one", "a.two", "a.one", ""])
        expect(seeded.mode == .automatic && seeded.folders.isEmpty && seeded.picks.map(\.ref) == ["item:a.one", "item:a.two"],
               "seeding picks each existing item once, unfiled, and stays automatic")
    }

    static func layout() throws {
        var list = MyList()
        try list.createFolder("TOOLS")
        try list.createFolder("Empty")
        try list.pick(.scan("port-8080-node"), name: "Tools web", section: .dashboards, folder: "TOOLS")
        try list.pick(.item("org.example.gateway"), folder: "TOOLS")
        try list.pick(.scan("port-9000-api"), name: "API", section: .servers)
        try list.pick(.scan("port-7000-gone"), name: "Old dashboard", section: .dashboards)
        try list.pick(.scan("port-8788-voice"), name: "Voice", section: .dashboards)
        try list.pick(.item("scan.port-8788-voice"))   // the same row, picked twice through an alias
        try list.pick(.item("org.example.removed"), name: "Removed", section: .gateways)
        let automatic = [
            entry(.scan("port-8080-node"), "Tools web", .dashboards),
            entry(.item("org.example.gateway"), "Gateway", .gateways),
            entry(.scan("port-9000-api"), "API", .servers, favorite: true),
            entry(.item("scan.port-8788-voice"), "Voice Hub", .dashboards),
            entry(.scan("port-1234-unpicked"), "Not picked", .servers),
            entry(.item("org.example.unpicked"), "Not picked item", .jobs),
        ]
        let entries = ManualLayout.entries(list, automatic: automatic, aliases: ["port-8788-voice": "scan.port-8788-voice"],
                                           names: ["scan:port-7000-gone": "My old dash"], hidden: ["item:org.example.removed"])
        let refs = entries.map(\.entry.ref)
        expect(!refs.contains(.scan("port-1234-unpicked")) && !refs.contains(.item("org.example.unpicked")), "manual shows only picks")
        expect(refs.filter { $0 == .item("scan.port-8788-voice") }.count == 1, "a row picked twice (scan key and item) shows once")
        expect(entries.first { $0.entry.ref == .item("scan.port-8788-voice") }?.pick == .scan("port-8788-voice"),
               "a scan pick now shown as an item resolves to that item")
        let gone = entries.first { $0.entry.ref == .scan("port-7000-gone") }?.entry
        expect(gone?.missing == true && gone?.name == "My old dash" && gone?.section == .dashboards,
               "a pick not in the scan stays, with the owner's name and its saved section")
        let removed = entries.first { $0.entry.ref == .item("org.example.removed") }?.entry
        expect(removed?.missing == true && removed?.hidden == true && removed?.section == .gateways, "a removed item stays as a missing row")

        let groups = ManualLayout.groups(entries, folders: list.folders, showHidden: false)
        let keys = groups.map { $0.folder.map { "folder:" + $0 } ?? $0.section?.rawValue ?? "favorites" }
        expect(keys == ["favorites", "folder:TOOLS", "folder:Empty", "dashboards"],
               "favorites, then folders in order (empty too), then automatic sections (got \(keys))")
        expect(groups[0].entries.map(\.ref) == [.scan("port-9000-api")], "favorites still sit on top in manual mode")
        expect(groups[1].entries.map(\.name) == ["Gateway", "Tools web"], "a folder holds its picks, sorted by name")
        expect(groups[2].entries.isEmpty, "an empty folder is shown, empty")
        expect(groups[3].entries.map(\.name) == ["My old dash", "Voice Hub"], "unfiled picks sit in their automatic section")
        let withHidden = ManualLayout.groups(entries, folders: list.folders, showHidden: true)
        expect(withHidden.contains { $0.section == .gateways && $0.entries.map(\.name) == ["Removed"] }, "hidden picks show with Show hidden")

        // Automatic view is unchanged by any of this.
        let auto = AutomaticLayout.groups(automatic, showHidden: false)
        expect(auto.flatMap(\.entries).count == automatic.count && auto.allSatisfy { $0.folder == nil },
               "the automatic view still shows everything, without folders")
    }

    static func persistence() throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/config/my-list.json"
        let store = MyListStore(path: path)
        expect(store.load() == .absent, "no file: absent")

        var list = MyList.seeded(itemIDs: ["org.example.gateway"])
        try list.createFolder("TOOLS")
        try list.pick(.scan("port-8080-node"), name: "Tools web", section: .dashboards, folder: "TOOLS")
        list.mode = .manual
        try store.save(list)
        expect(store.load() == .list(list), "round-trip")
        // A relaunch is a new store on the same path.
        expect(MyListStore(path: path).load() == .list(list), "relaunch reads the same list")
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600, "the file is private (0600)")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir + "/config").filter { $0 != "my-list.json" }
        expect(leftovers.isEmpty, "no temporary file is left behind (got \(leftovers))")
        let text = String(decoding: try Data(contentsOf: URL(fileURLWithPath: path)), as: UTF8.self)
        expect(text.contains("\"schema\" : \"services-hub-my-list/1\""), "the file is versioned")

        // Mode switch through the store keeps both lists.
        var switched = list
        switched.mode = .automatic
        try store.save(switched)
        guard case .list(let reread) = store.load() else { expect(false, "reread after mode switch"); return }
        expect(reread.mode == .automatic && reread.folders == list.folders && reread.picks == list.picks, "a saved mode switch keeps folders and picks")

        // Foreign, newer or broken files are refused and never overwritten.
        let foreign: [(String, Data)] = [
            ("another app's JSON", Data("{\"hello\": \"world\"}".utf8)),
            ("a newer version", Data("{\"schema\":\"services-hub-my-list/2\",\"mode\":\"manual\",\"folders\":[],\"picks\":[]}".utf8)),
            ("an unknown mode", Data("{\"schema\":\"services-hub-my-list/1\",\"mode\":\"grid\",\"folders\":[],\"picks\":[]}".utf8)),
            ("a pick in a missing folder", Data("{\"schema\":\"services-hub-my-list/1\",\"mode\":\"manual\",\"folders\":[],\"picks\":[{\"ref\":\"scan:x\",\"folder\":\"Nope\"}]}".utf8)),
            ("a bad ref", Data("{\"schema\":\"services-hub-my-list/1\",\"mode\":\"manual\",\"folders\":[],\"picks\":[{\"ref\":\"file:/etc/passwd\"}]}".utf8)),
            ("duplicate folders", Data("{\"schema\":\"services-hub-my-list/1\",\"mode\":\"manual\",\"folders\":[\"A\",\"a\"],\"picks\":[]}".utf8)),
            ("not JSON", Data("not json".utf8)),
        ]
        for (what, bytes) in foreign {
            try bytes.write(to: URL(fileURLWithPath: path))
            expect(store.load() == .refused, "\(what) is refused")
            do { try store.save(list); expect(false, "\(what) is overwritten") }
            catch { expect(error as? MyListError == .refused, "saving over \(what) fails closed") }
            expect((try? Data(contentsOf: URL(fileURLWithPath: path))) == bytes, "\(what) is left byte-identical")
        }

        // A symlink in its place (even to a valid list) is refused and left alone.
        try FileManager.default.removeItem(atPath: path)
        let elsewhere = dir + "/elsewhere.json"
        try MyListStore(path: elsewhere).save(list)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: elsewhere)
        expect(store.load() == .refused, "a symlink is refused")
        expect((try? store.save(MyList())) == nil, "a symlink is never written through")
        expect(MyListStore(path: elsewhere).load() == .list(list), "its target is untouched")
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: dir + "/nowhere")
        expect(store.load() == .refused, "a dangling symlink is refused too")
        try FileManager.default.removeItem(atPath: path)

        // A directory in its place is refused.
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        expect(store.load() == .refused && (try? store.save(list)) == nil, "a folder in its place is refused")
        try FileManager.default.removeItem(atPath: path)

        // Too large.
        try Data(count: MyListStore.maximumBytes + 1).write(to: URL(fileURLWithPath: path))
        expect(store.load() == .refused, "an oversized file is refused")
        try FileManager.default.removeItem(atPath: path)

        // An invalid list is never written.
        var invalid = list
        invalid.picks.append(MyListPick(ref: "scan:x", folder: "Nope"))
        expect((try? store.save(invalid)) == nil && store.load() == .absent, "an invalid list is never written")
    }

    // MARK: - Review pass 1

    /// Finding 1: a list the writer accepts must be one the reader accepts.
    static func saveRespectsReadLimit() throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/my-list.json"
        let store = MyListStore(path: path)

        var small = MyList()
        try small.createFolder("Home")
        try small.pick(.scan("port-1-small"), name: "Small", section: .servers, folder: "Home")
        try store.save(small)
        let smallBytes = try Data(contentsOf: URL(fileURLWithPath: path))

        // 2,000 valid picks, 256-byte keys, 64-emoji names and folder: every
        // count and field limit holds, the encoded bytes do not.
        let emoji = String(repeating: "😀", count: MyList.maximumNameLength)
        func big(_ picks: Int) throws -> MyList {
            var list = MyList()
            try list.createFolder(emoji)
            for index in 0..<picks {
                let prefix = "k\(index)-"
                let key = prefix + String(repeating: "x", count: MyList.maximumKeyLength - prefix.utf8.count)
                try list.pick(.scan(key), name: emoji, section: .servers, folder: emoji)
            }
            return list
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let full = try big(MyList.maximumPicks)
        expect(full.isValid && full.picks.count == MyList.maximumPicks, "the multibyte model is valid by count and field rules")
        expect(try encoder.encode(full).count > MyListStore.maximumBytes, "…and its encoded size is above the read limit")

        do { try store.save(full); expect(false, "an oversized list is saved") }
        catch { expect(error as? MyListError == .tooLarge, "an oversized list is refused as too large (got \(error))") }
        expect((try? Data(contentsOf: URL(fileURLWithPath: path))) == smallBytes, "the refused save left the previous bytes untouched")
        expect(store.load() == .list(small), "the previous list still loads")
        expect(MyListStore(path: path).load() == .list(small), "a relaunch still loads the previous list")
        var next = small
        try next.createFolder("Lab")
        try store.save(next)
        expect(MyListStore(path: path).load() == .list(next), "ordinary changes are not locked out afterwards")
        let leftovers = (try FileManager.default.contentsOfDirectory(atPath: dir)).filter { $0.hasSuffix(".tmp") }
        expect(leftovers.isEmpty, "no temporary file is left behind")

        // The largest multibyte list that fits is written and read back.
        var low = 1, high = MyList.maximumPicks
        while low < high {
            let mid = (low + high + 1) / 2
            if try encoder.encode(try big(mid)).count <= MyListStore.maximumBytes { low = mid } else { high = mid - 1 }
        }
        let fits = try big(low)
        expect(low < MyList.maximumPicks, "the byte limit bites before the pick limit for this shape")
        try store.save(fits)
        expect(MyListStore(path: path).load() == .list(fits), "a list right under the limit saves and loads (\(low) picks)")
        expect(try encoder.encode(try big(low + 1)).count > MyListStore.maximumBytes, "one more pick is over the limit")
        let atLimit = try Data(contentsOf: URL(fileURLWithPath: path))
        expect((try? store.save(try big(low + 1))) == nil && (try? Data(contentsOf: URL(fileURLWithPath: path))) == atLimit,
               "one more pick is refused and the file stays byte-identical")
    }

    /// Finding 2: the old scan key of an item Add from scan made still
    /// reaches that item without the row in the scan, and after a relaunch.
    static func migratedAliases() throws {
        let key = "port-8086-p2-api"
        let item = "scan." + key
        var list = MyList()
        try list.createFolder("TOOLS")
        try list.pick(.scan(key), name: "API", section: .servers, folder: "TOOLS")
        list.replace(.scan(key), with: .item(item))   // Add from scan
        expect(list.isPicked(.item(item)) && !list.isPicked(.scan(key)), "the pick moved to the item")

        /// What the app does for `move`/`unpick <value>`: resolve the value,
        /// then every stored pick that shows as it.
        func reached(_ list: MyList, _ value: String, enabled: Set<String>, rows: Set<String>) -> [AutomaticEntry.Ref] {
            let aliases = rows.contains(key) && enabled.contains(item) ? [key: item] : [:]
            guard let given = list.resolve(value, enabledItemIDs: enabled, scanKeys: rows) else { return [] }
            var shown = given
            if case .scan(let scanKey) = given, let id = aliases[scanKey] { shown = .item(id) }
            return list.storedRefs(given: given, shown: shown, aliases: aliases)
        }
        let present = reached(list, key, enabled: [item], rows: [key])
        expect(present == [.item(item)], "old key, row present: reaches the item (got \(present))")
        let absent = reached(list, key, enabled: [item], rows: [])
        expect(absent == [.item(item)], "old key, row gone from the scan: reaches the item (got \(absent))")
        expect(reached(list, key, enabled: [], rows: []) == [.item(item)], "old key, item no longer enabled but still picked: reaches the pick")
        expect(reached(list, item, enabled: [item], rows: []) == [.item(item)], "the item id reaches it too")

        // Relaunch before any scan: the list comes back from the file.
        let dir = scratch()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try MyListStore(path: dir + "/my-list.json").save(list)
        guard case .list(var relaunched) = MyListStore(path: dir + "/my-list.json").load() else { expect(false, "reload"); return }
        let after = reached(relaunched, key, enabled: [item], rows: [])
        expect(after == [.item(item)], "old key after a relaunch, no scan yet (got \(after))")
        try relaunched.createFolder("Lab")
        for ref in after { try relaunched.move(ref, to: "Lab") }
        expect(relaunched.picks.first?.folder == "Lab", "move through the old key lands on the item")
        for ref in reached(relaunched, key, enabled: [item], rows: []) { try relaunched.unpick(ref) }
        expect(relaunched.picks.isEmpty, "unpick through the old key removes the item's pick")

        // Not guessed: other values, and other items, do not resolve.
        expect(list.resolve("port-1-other", enabledItemIDs: [item], scanKeys: []) == nil, "an unrelated key resolves to nothing")
        expect(list.resolve("scan.port-8086-p2-api", enabledItemIDs: [], scanKeys: []) == .item(item), "the item id still resolves from the pick alone")
        expect(MyList().resolve(key, enabledItemIDs: [], scanKeys: []) == nil, "nothing enabled or picked: not found")
        expect(MyList().resolve(key, enabledItemIDs: [item], scanKeys: []) == .item(item), "an enabled item is reached by its old key even when unpicked")
    }

    /// #37: a kept pick of the item Add from scan made stays reachable by
    /// its old scan key when that service is switched off (manifest not
    /// enabled) while its program still listens: the old key names the
    /// kept pick, not the bare scan row, whether or not the row is in the
    /// scan. An ordinary scan-only pick keeps resolving to its scan row.
    static func switchedOffKeptPick() throws {
        let key = "port-8086-p2-api"
        let item = "scan." + key
        var list = MyList()
        try list.createFolder("TOOLS")
        try list.createFolder("Lab")
        try list.pick(.scan(key), name: "API", section: .servers, folder: "TOOLS")
        list.replace(.scan(key), with: .item(item))   // Add from scan

        /// What `ServicesAppState.pickTarget` + `storedPicks` do: the scan
        /// row is shown as the item only while that item is enabled.
        func reached(_ list: MyList, _ value: String, enabled: Set<String>, rows: Set<String>) -> [AutomaticEntry.Ref] {
            let aliases = rows.contains(key) && enabled.contains(item) ? [key: item] : [:]
            guard let given = list.resolve(value, enabledItemIDs: enabled, scanKeys: rows) else { return [] }
            var shown = given
            if case .scan(let scanKey) = given, let id = aliases[scanKey] { shown = .item(id) }
            return list.storedRefs(given: given, shown: shown, aliases: aliases)
        }

        // Service on/off x scan row present/absent: always the kept pick.
        for on in [true, false] {
            for present in [true, false] {
                let enabled: Set<String> = on ? [item] : []
                let rows: Set<String> = present ? [key] : []
                let state = "service \(on ? "on" : "off"), row \(present ? "present" : "absent")"
                expect(list.resolve(key, enabledItemIDs: enabled, scanKeys: rows) == .item(item),
                       "\(state): the old key names the kept pick (got \(String(describing: list.resolve(key, enabledItemIDs: enabled, scanKeys: rows))))")
                let refs = reached(list, key, enabled: enabled, rows: rows)
                expect(refs == [.item(item)], "\(state): move/unpick reach the kept pick (got \(refs))")

                // The same model calls the app makes, with the same checks.
                var moved = list
                for ref in refs { try moved.move(ref, to: "Lab") }
                expect(!refs.isEmpty && moved.picks.first { $0.ref == "item:" + item }?.folder == "Lab", "\(state): move by the old key files the kept pick")
                var unfiled = list
                for ref in refs { try unfiled.move(ref, to: nil) }
                expect(!refs.isEmpty && unfiled.picks.first { $0.ref == "item:" + item }?.folder == nil, "\(state): move by the old key to auto unfiles it")
                var refused = list
                do {
                    for ref in refs { try refused.move(ref, to: "Nope") }
                    expect(false, "\(state): a move into an unknown folder is refused")
                } catch { expect(error as? MyListError == .noSuchFolder && refused == list, "\(state): an unknown folder is refused, nothing changed") }
                var unpicked = list
                for ref in refs { try unpicked.unpick(ref) }
                expect(!refs.isEmpty && unpicked.picks.isEmpty, "\(state): unpick by the old key removes the kept pick")
                expect(reached(unpicked, key, enabled: enabled, rows: rows).isEmpty, "\(state): once unpicked the old key reaches no pick")
            }
        }

        // An ordinary scan-only pick keeps resolving to its scan row.
        let other = "port-8087-p2-web"
        var plain = MyList()
        try plain.pick(.scan(other), name: "Web", section: .servers)
        expect(plain.resolve(other, enabledItemIDs: [], scanKeys: [other]) == .scan(other), "a scan-only pick, row present: the scan row")
        expect(plain.resolve(other, enabledItemIDs: [], scanKeys: []) == .scan(other), "a scan-only pick, row absent: still the scan row")
        expect(MyList().resolve(other, enabledItemIDs: [], scanKeys: [other]) == .scan(other), "an unpicked scan row is still the scan row (unpick then says not picked)")
        expect(list.resolve(other, enabledItemIDs: [], scanKeys: [other]) == .scan(other), "another key never names the kept pick")

        // Service off, row present, and the bare row picked again: the old
        // key names that exact scan pick; the kept item stays reachable by its id.
        var both = list
        try both.pick(.scan(key), name: "API", section: .servers)
        expect(both.resolve(key, enabledItemIDs: [], scanKeys: [key]) == .scan(key), "the row picked again: the key names that scan pick")
        expect(reached(both, key, enabled: [], rows: [key]) == [.scan(key)], "unpick by the key takes only the scan pick")
        expect(both.resolve(item, enabledItemIDs: [], scanKeys: [key]) == .item(item), "the kept pick is still reached by its item id")
        try both.unpick(.scan(key))
        expect(both.resolve(key, enabledItemIDs: [], scanKeys: [key]) == .item(item), "with the scan pick gone the key names the kept pick again")

        // A value that is itself a picked item id keeps naming that item.
        var exact = list
        try exact.pick(.item(key))
        expect(exact.resolve(key, enabledItemIDs: [], scanKeys: []) == .item(key), "an exact item pick of that name wins over the migrated alias")
    }

    /// Finding 4: every name the model accepts is one the CLI can address;
    /// names the CLI cannot take are refused by the model.
    static func folderNamesMatchCLI() throws {
        let names = ["Work", "TOOLS", "a-b", "Work-1", "Ünï cödé", "日本語", "😀", "  Work  ", "x y", "Work.", "-Work", "--json", "-", "- x", " -Work",
                     "auto", "Auto", "token=abc", "", "   "]
        for raw in names {
            let name = MyList.normalizedFolderName(raw)
            if raw.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("-") {
                expect(name == nil, "\(raw.debugDescription) is refused by the model")
            }
            guard let name else { continue }
            let other = name + "2"
            var accepted = true
            for action in ["create", "delete", "up", "down"] {
                let request = try? ControlRequest.parse(["folder", action, name])
                accepted = accepted && request?.action == action && request?.folder == name
            }
            let rename = try? ControlRequest.parse(["folder", "rename", name, other])
            accepted = accepted && rename?.folder == name && rename?.name == other
            let move = try? ControlRequest.parse(["move", "scan.port-1-x", name])
            accepted = accepted && move?.folder == name
            expect(accepted, "\(name.debugDescription): the model accepts it, so the CLI can create, rename, delete, order and move into it")
            let renameBack = try? ControlRequest.parse(["folder", "rename", other, name])
            expect(renameBack?.name == name, "\(name.debugDescription) can also be a rename target")
        }
        expect(names.filter { MyList.normalizedFolderName($0) != nil } == ["Work", "TOOLS", "a-b", "Work-1", "Ünï cödé", "日本語", "😀", "  Work  ", "x y", "Work."],
               "the ordinary names keep working")

        for bad in ["-Work", "--json", "-", "- x", " -Work"] {
            expect((try? ControlRequest.parse(["folder", "create", bad.trimmingCharacters(in: .whitespaces)])) == nil, "the CLI cannot create \(bad.debugDescription)")
            var list = MyList()
            do { try list.createFolder(bad); expect(false, "createFolder \(bad.debugDescription)") }
            catch { expect(error as? MyListError == .invalidName, "create \(bad.debugDescription) is an invalid name") }
            try list.createFolder("Work")
            do { try list.renameFolder("Work", to: bad); expect(false, "rename to \(bad.debugDescription)") }
            catch { expect(error as? MyListError == .invalidName, "rename to \(bad.debugDescription) is an invalid name") }
            expect(list.folders == ["Work"], "the refused names changed nothing")
        }

        // A file naming such a folder is not one this version writes.
        let dir = scratch()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/my-list.json"
        try Data("{\"schema\":\"services-hub-my-list/1\",\"mode\":\"manual\",\"folders\":[\"--json\"],\"picks\":[]}".utf8).write(to: URL(fileURLWithPath: path))
        expect(MyListStore(path: path).load() == .refused, "a stored folder the CLI cannot address is refused on load")
    }

    static func main() throws {
        try modelRules()
        try layout()
        try persistence()
        try saveRespectsReadLimit()
        try migratedAliases()
        try switchedOffKeptPick()
        try folderNamesMatchCLI()
        if failures.isEmpty {
            print("MyListTests: PASS (\(checks) checks)")
        } else {
            for failure in failures { print("FAIL: \(failure)") }
            exit(1)
        }
    }
}

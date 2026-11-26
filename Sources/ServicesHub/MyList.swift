import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Automatic shows everything the scan finds (#28, phase 1); Manual shows
/// only what the owner picked, in their own folders (phase 2).
enum ViewMode: String, Codable, CaseIterable {
    case automatic
    case manual

    /// Automatic would show the current scan result in place of its deleted
    /// manifest. Manual can delete the manifest regardless of scan matches.
    func showsDelete(representedByScan: Bool) -> Bool {
        self == .manual || !representedByScan
    }
}

/// One picked row: a list item (`item:<manifest id>`) or a scan result
/// (`scan:<scan key>`), with its folder. `name` and `section` are what the
/// row was when it was picked, so it can still be named and placed while
/// it is not in the last scan.
struct MyListPick: Codable, Equatable {
    var ref: String
    var folder: String?
    var name: String?
    var section: ServiceSection?

    var target: AutomaticEntry.Ref? { MyList.parseRef(ref) }
}

enum MyListError: Error, Equatable {
    /// Empty, too long, credential-shaped, starting with `-`, or the reserved word `auto`.
    case invalidName
    case folderExists
    case noSuchFolder
    case folderNotEmpty
    case notPicked
    case tooMany
    /// The file on disk is not one this version wrote: never overwritten.
    case refused
    /// The encoded list is larger than this version reads back: not written.
    case tooLarge
}

/// The owner's manual view (#28 phase 2): the mode, user-named folders in
/// their order, and the picked rows. Display only, like names, hides and
/// stars: picking never adds, trusts or controls anything, and no manifest
/// is ever rewritten. Stored as one versioned JSON file (`MyListStore`).
struct MyList: Codable, Equatable {
    static let schema = "services-hub-my-list/1"
    static let maximumFolders = 100
    static let maximumPicks = 2000
    static let maximumNameLength = 64
    static let maximumKeyLength = 256
    /// `move <id> auto` means "no folder": no folder may be called that.
    static let reservedFolderName = "auto"

    var schema = MyList.schema
    var mode: ViewMode = .automatic
    var folders: [String] = []
    var picks: [MyListPick] = []

    /// The first list ever written: the owner's existing items (today's
    /// manifests) become picks without a folder, so switching to Manual
    /// keeps everything they set up. Mode stays Automatic.
    static func seeded(itemIDs: [String]) -> MyList {
        var list = MyList()
        var seen = Set<String>()
        for id in itemIDs where validKey(id) && seen.insert(id).inserted && list.picks.count < maximumPicks {
            list.picks.append(MyListPick(ref: storageKey(.item(id))))
        }
        return list
    }

    // MARK: - Refs

    static func storageKey(_ ref: AutomaticEntry.Ref) -> String { AutomaticLayout.storageKey(ref) }

    static func parseRef(_ raw: String) -> AutomaticEntry.Ref? {
        if raw.hasPrefix("item:") {
            let key = String(raw.dropFirst(5))
            return validKey(key) ? .item(key) : nil
        }
        if raw.hasPrefix("scan:") {
            let key = String(raw.dropFirst(5))
            return validKey(key) ? .scan(key) : nil
        }
        return nil
    }

    static func validKey(_ key: String) -> Bool {
        !key.isEmpty && key.utf8.count <= maximumKeyLength
            && !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            && !key.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains)
    }

    // MARK: - Names

    /// A folder name is one line of plain text: trimmed, 1–64 characters,
    /// nothing credential-shaped, not `auto`, and not starting with `-` (the
    /// CLI reads such a word as an option, so it could never address it).
    static func normalizedFolderName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maximumNameLength, !trimmed.hasPrefix("-"),
              !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              ControlSafety.safeLabel(trimmed),
              trimmed.caseInsensitiveCompare(reservedFolderName) != .orderedSame else { return nil }
        return trimmed
    }

    /// The stored folder for a name, matched without regard to case.
    func folder(named raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return folders.first { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    func pickIndex(_ ref: AutomaticEntry.Ref) -> Int? {
        let key = Self.storageKey(ref)
        return picks.firstIndex { $0.ref == key }
    }

    func isPicked(_ ref: AutomaticEntry.Ref) -> Bool { pickIndex(ref) != nil }

    /// The row a CLI value (`unpick`, `move`) names: an enabled item, a scan
    /// key of the last scan, a pick that is in neither any more, or a scan
    /// key whose row Add from scan made the item `scan.<key>`: that item while
    /// it is enabled or still picked, with or without the row in the current
    /// scan, and after a relaunch. A kept pick of that item wins over the
    /// bare scan row (#37): with the item switched off its row is no longer
    /// shown as the item, so the scan row would reach no pick. A pick of
    /// the value itself (the row picked again, or an item of that id) stays
    /// what the value names.
    func resolve(_ value: String, enabledItemIDs: Set<String>, scanKeys: Set<String>) -> AutomaticEntry.Ref? {
        if enabledItemIDs.contains(value) { return .item(value) }
        let made = "scan.\(value)"
        if isPicked(.item(made)), !isPicked(.scan(value)), !isPicked(.item(value)) { return .item(made) }
        if scanKeys.contains(value) { return .scan(value) }
        if isPicked(.item(value)) { return .item(value) }
        if isPicked(.scan(value)) { return .scan(value) }
        if enabledItemIDs.contains(made) { return .item(made) }
        return nil
    }

    /// Every stored pick that shows as the row `given` names, `shown` being
    /// the row it is displayed as (`aliases`: scan key → list item id).
    func storedRefs(given: AutomaticEntry.Ref, shown: AutomaticEntry.Ref, aliases: [String: String]) -> [AutomaticEntry.Ref] {
        picks.compactMap(\.target).filter { ref in
            if ref == given || ref == shown { return true }
            if case .scan(let key) = ref, let id = aliases[key] { return .item(id) == shown }
            return false
        }
    }

    func members(of folder: String) -> [MyListPick] { picks.filter { $0.folder == folder } }

    // MARK: - Changes

    /// Adds a pick (in no folder unless `folder` is given). Returns false when
    /// it was already picked: nothing changes then.
    @discardableResult
    mutating func pick(_ ref: AutomaticEntry.Ref, name: String? = nil, section: ServiceSection? = nil,
                       folder: String? = nil) throws -> Bool {
        let key: String
        switch ref { case .item(let k), .scan(let k): key = k }
        guard Self.validKey(key) else { throw MyListError.notPicked }
        if isPicked(ref) { return false }
        guard picks.count < Self.maximumPicks else { throw MyListError.tooMany }
        let stored = try folder.map { raw -> String in
            guard let found = self.folder(named: raw) else { throw MyListError.noSuchFolder }
            return found
        }
        let safeName = name.flatMap { $0.count <= Self.maximumNameLength && ControlSafety.safeLabel($0) ? $0 : nil }
        picks.append(MyListPick(ref: Self.storageKey(ref), folder: stored, name: safeName, section: section))
        return true
    }

    mutating func unpick(_ ref: AutomaticEntry.Ref) throws {
        guard let index = pickIndex(ref) else { throw MyListError.notPicked }
        picks.remove(at: index)
    }

    /// Moves a pick into a folder, or back to its automatic section (nil).
    mutating func move(_ ref: AutomaticEntry.Ref, to folder: String?) throws {
        guard let index = pickIndex(ref) else { throw MyListError.notPicked }
        let stored = try folder.map { raw -> String in
            guard let found = self.folder(named: raw) else { throw MyListError.noSuchFolder }
            return found
        }
        picks[index].folder = stored
    }

    /// A row that is now shown as another (Add from scan made an item of a
    /// picked scan row): the pick and its folder move to the new ref.
    mutating func replace(_ old: AutomaticEntry.Ref, with new: AutomaticEntry.Ref) {
        guard let index = pickIndex(old) else { return }
        if isPicked(new) { picks.remove(at: index); return }
        picks[index].ref = Self.storageKey(new)
    }

    @discardableResult
    mutating func createFolder(_ raw: String) throws -> String {
        guard let name = Self.normalizedFolderName(raw) else { throw MyListError.invalidName }
        guard folder(named: name) == nil else { throw MyListError.folderExists }
        guard folders.count < Self.maximumFolders else { throw MyListError.tooMany }
        folders.append(name)
        return name
    }

    /// Renames a folder; its items go with it. Changing only the case is fine.
    @discardableResult
    mutating func renameFolder(_ raw: String, to newRaw: String) throws -> String {
        guard let old = folder(named: raw), let index = folders.firstIndex(of: old) else { throw MyListError.noSuchFolder }
        guard let name = Self.normalizedFolderName(newRaw) else { throw MyListError.invalidName }
        if let clash = folder(named: name), clash != old { throw MyListError.folderExists }
        folders[index] = name
        for i in picks.indices where picks[i].folder == old { picks[i].folder = name }
        return name
    }

    /// Only an empty folder can be deleted: nothing is ever dropped from the
    /// list by deleting its folder.
    mutating func deleteFolder(_ raw: String) throws {
        guard let name = folder(named: raw), let index = folders.firstIndex(of: name) else { throw MyListError.noSuchFolder }
        guard members(of: name).isEmpty else { throw MyListError.folderNotEmpty }
        folders.remove(at: index)
    }

    /// Up (-1) or down (+1) by one place; false at the top or bottom.
    @discardableResult
    mutating func moveFolder(_ raw: String, by offset: Int) throws -> Bool {
        guard let name = folder(named: raw), let index = folders.firstIndex(of: name) else { throw MyListError.noSuchFolder }
        let target = index + (offset < 0 ? -1 : 1)
        guard folders.indices.contains(target) else { return false }
        folders.swapAt(index, target)
        return true
    }

    // MARK: - Validation

    /// Everything a file must satisfy to be read; anything else is refused.
    var isValid: Bool {
        guard schema == Self.schema, folders.count <= Self.maximumFolders, picks.count <= Self.maximumPicks else { return false }
        var folderNames = Set<String>()
        for folder in folders {
            guard Self.normalizedFolderName(folder) == folder, folderNames.insert(folder.lowercased()).inserted else { return false }
        }
        var refs = Set<String>()
        for pick in picks {
            guard pick.target != nil, refs.insert(pick.ref).inserted,
                  pick.folder.map(folders.contains) ?? true,
                  pick.name.map({ $0.count <= Self.maximumNameLength && ControlSafety.safeLabel($0) }) ?? true else { return false }
        }
        return true
    }
}

/// A picked row as the manual view shows it: the row it resolves to (the
/// automatic view's entry, or a placeholder when it is not there), its
/// folder, and the pick it came from.
struct ManualEntry: Equatable {
    let pick: AutomaticEntry.Ref
    let folder: String?
    let entry: AutomaticEntry
}

enum ManualLayout {
    /// Every pick once, resolved against the automatic view. A scan pick
    /// whose row is now shown as a list item (`aliases`: scan key → item
    /// id) is that item. A pick found nowhere stays visible as a missing
    /// row with its saved name and section (`names`, `hidden`, `favorites`:
    /// curation storage keys). The first pick of a row wins.
    static func entries(_ list: MyList, automatic: [AutomaticEntry], aliases: [String: String],
                        names: [String: String] = [:], hidden: Set<String> = [], favorites: Set<String> = []) -> [ManualEntry] {
        let byRef = Dictionary(automatic.map { ($0.ref, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<AutomaticEntry.Ref>()
        var result: [ManualEntry] = []
        for pick in list.picks {
            guard let ref = pick.target else { continue }
            var entry: AutomaticEntry
            if let found = byRef[ref] {
                entry = found
            } else if case .scan(let key) = ref, let id = aliases[key], let found = byRef[.item(id)] {
                entry = found
            } else {
                let key = MyList.storageKey(ref)
                let fallback: String
                switch ref { case .item(let k), .scan(let k): fallback = k }
                entry = AutomaticEntry(ref: ref, name: names[key] ?? pick.name ?? fallback,
                                       section: pick.section ?? .jobs, favorite: favorites.contains(key),
                                       hidden: hidden.contains(key))
                entry.missing = true
            }
            guard seen.insert(entry.ref).inserted else { continue }
            result.append(ManualEntry(pick: ref, folder: pick.folder, entry: entry))
        }
        return result
    }

    /// Favorites first, then the owner's folders in their order (empty ones
    /// too, so they can be filled), then the automatic sections for picks
    /// without a folder. Inside a group rows sort as in the automatic view.
    static func groups(_ entries: [ManualEntry], folders: [String], showHidden: Bool) -> [AutomaticGroup] {
        let shown = entries.filter { showHidden || !$0.entry.hidden }
        var result: [AutomaticGroup] = []
        let favorites = AutomaticLayout.sorted(shown.filter(\.entry.favorite).map(\.entry))
        if !favorites.isEmpty { result.append(AutomaticGroup(section: nil, entries: favorites)) }
        for folder in folders {
            let members = AutomaticLayout.sorted(shown.filter { !$0.entry.favorite && $0.folder == folder }.map(\.entry))
            result.append(AutomaticGroup(section: nil, entries: members, folder: folder))
        }
        for section in ServiceSection.allCases {
            let members = AutomaticLayout.sorted(shown.filter { !$0.entry.favorite && $0.folder == nil && $0.entry.section == section }.map(\.entry))
            if !members.isEmpty { result.append(AutomaticGroup(section: section, entries: members)) }
        }
        return result
    }
}

/// `my-list.json` in the config folder: versioned, written atomically
/// (private temporary file, flushed, renamed over), and never overwritten
/// unless it is a file this version wrote. A foreign, unreadable or newer
/// file is refused: the app then shows the automatic view and every change
/// to the list fails until the owner moves that file away.
struct MyListStore {
    static let maximumBytes = 1 << 20

    enum Loaded: Equatable {
        case absent
        case list(MyList)
        case refused
    }

    let path: String

    func load() -> Loaded {
        let fm = FileManager.default
        guard let attributes = try? fm.attributesOfItem(atPath: path) else {
            // lstat failed: nothing there (a dangling symlink still has attributes).
            return fm.fileExists(atPath: path) ? .refused : .absent
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let size = (attributes[.size] as? NSNumber)?.intValue, size <= Self.maximumBytes,
              let data = fm.contents(atPath: path), data.count <= Self.maximumBytes,
              let list = try? JSONDecoder().decode(MyList.self, from: data), list.isValid else { return .refused }
        return .list(list)
    }

    /// Writes `list`, re-checking first that what is on disk may be replaced.
    func save(_ list: MyList) throws {
        guard list.isValid else { throw MyListError.invalidName }
        guard load() != .refused else { throw MyListError.refused }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(list)
        // The reader refuses anything above `maximumBytes`: never replace a
        // readable file with one this version would then refuse (multibyte
        // names can push a list with valid counts past it).
        guard data.count <= Self.maximumBytes else { throw MyListError.tooLarge }
        let directory = (path as NSString).deletingLastPathComponent
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory) {
            try fm.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let temporary = "\(directory)/.my-list-\(UUID().uuidString).tmp"
        guard fm.createFile(atPath: temporary, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw MyListError.refused
        }
        defer { try? fm.removeItem(atPath: temporary) }
        if let handle = FileHandle(forWritingAtPath: temporary) {
            try? handle.synchronize()
            try? handle.close()
        }
        // Checked once more right before the rename: a foreign file that
        // appeared meanwhile is left alone.
        guard load() != .refused,
              temporary.withCString({ from in path.withCString { to in rename(from, to) == 0 } }) else {
            throw MyListError.refused
        }
    }
}

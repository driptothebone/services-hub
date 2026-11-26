import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `~/.local/bin/services-hub`, a symlink to the app's bundled
/// `Contents/Helpers/services-hub` (#31). The app makes it by itself at launch
/// when the path is free (or holds a broken link of ours); Settings › Agents
/// and `services-hub cli status|install|remove` show, remove and reinstall it.
///
/// Rules: the link is only ever created where nothing exists, or replaced
/// when it is already a symlink into a Services Hub app bundle (see
/// `isServicesHubApp`: a bundle with Services Hub's identifier, or, where the
/// bundle is gone or has no Info.plist, one named Services Hub). A file, a
/// folder or a symlink to anything else, including a link into another app's
/// `Contents/Helpers/services-hub`, working or dangling, is someone else's and
/// is never overwritten, followed or removed. When the user removes the link,
/// that is remembered (a marker file next to the manifests), so the next launch
/// does not bring it back; installing it again (Reinstall, `cli install`)
/// forgets that.
///
/// Foundation only, shared by the app and the CLI, so both apply one rule.
struct CLILink {
    enum State: Equatable {
        /// A symlink to this copy's helper.
        case installed
        /// Nothing at the path.
        case missing
        /// A symlink into another Services Hub app (the target as written).
        case otherCopy(target: String)
        /// A symlink to anything else.
        case foreignLink(target: String)
        /// A file, folder or anything that is not a symlink.
        case foreignFile

        var isOurs: Bool {
            switch self {
            case .installed, .otherCopy: return true
            default: return false
            }
        }

        var name: String {
            switch self {
            case .installed: return "installed"
            case .missing: return "missing"
            case .otherCopy: return "other_copy"
            case .foreignLink: return "foreign_link"
            case .foreignFile: return "foreign_file"
            }
        }
    }

    /// What `ensureAtLaunch` did. It never throws: the launch must not fail.
    enum LaunchOutcome: Equatable {
        case linked
        case alreadyLinked
        /// The user removed the link; it stays removed.
        case keptRemoved
        /// This copy has no bundled helper (a development build): nothing to link.
        case noHelper
        /// Someone else's file, or a working link to another copy: left alone.
        case leftAlone(State)
        case failed(String)
    }

    struct Failure: Error, Equatable {
        enum Kind: Equatable { case foreign, noHelper, failed }
        let kind: Kind
        let message: String
    }

    let linkPath: String
    /// The bundled helper this copy links to; nil for a copy with none (a
    /// standalone or development CLI), which can show the link but not make it.
    let helperPath: String?
    let memory: CLILinkMemory

    init(home: String, helperPath: String?, memory: CLILinkMemory? = nil) {
        linkPath = (home as NSString).appendingPathComponent(".local/bin/services-hub")
        self.helperPath = helperPath
        self.memory = memory ?? FileCLILinkMemory(home: home)
    }

    var binDirectory: String { (linkPath as NSString).deletingLastPathComponent }

    /// `<App>.app/Contents/Helpers/services-hub` of the bundle at `bundleURL`.
    static func helperPath(bundleURL: URL) -> String {
        bundleURL.appendingPathComponent("Contents/Helpers/services-hub").path
    }

    /// The helper a CLI process stands for: its own executable (links
    /// resolved) when that is `Contents/Helpers/services-hub` inside a Services
    /// Hub app; nil for a standalone or development copy, which has nothing to
    /// link.
    static func bundledHelper(executable: String) -> String? {
        let parts = (standardized(executable) as NSString).pathComponents
        guard parts.count >= 5 else { return nil }
        let tail = Array(parts.suffix(4))
        guard tail[0].hasSuffix(".app"), tail[1] == "Contents", tail[2] == "Helpers", tail[3] == "services-hub",
              isServicesHubApp(NSString.path(withComponents: Array(parts.dropLast(3)))) else { return nil }
        return standardized(executable)
    }

    // MARK: State

    /// Reads the path without following it.
    func state() -> State {
        var info = stat()
        guard lstat(linkPath, &info) == 0 else { return .missing }
        guard (info.st_mode & S_IFMT) == S_IFLNK else { return .foreignFile }
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: linkPath) else { return .foreignFile }
        // This copy's own helper is ours whatever its bundle is called.
        if let helperPath, Self.resolve(target, from: binDirectory) == Self.standardized(helperPath) { return .installed }
        return Self.pointsIntoApp(target, from: binDirectory) ? .otherCopy(target: target) : .foreignLink(target: target)
    }

    var removedByUser: Bool { memory.removed }

    /// The helper this copy would link to exists and is executable.
    var helperExists: Bool { helperPath.map { access($0, X_OK) == 0 } ?? false }

    /// Services Hub's bundle identifier (Info-Services.plist, checked by a test).
    static let bundleIdentifier = "com.local.servicesapp"

    /// A link target is ours when it names
    /// `<something>.app/Contents/Helpers/services-hub` and that app is a
    /// Services Hub app (`isServicesHubApp`). The bundle layout alone proves nothing.
    static func pointsIntoApp(_ target: String, from directory: String) -> Bool {
        let parts = (resolve(target, from: directory) as NSString).pathComponents
        guard parts.count >= 5 else { return false }
        let tail = Array(parts.suffix(4))
        guard tail[0].hasSuffix(".app") && tail[0].count > 4 && tail[1] == "Contents" && tail[2] == "Helpers"
            && tail[3] == "services-hub" else { return false }
        return isServicesHubApp(NSString.path(withComponents: Array(parts.dropLast(3))))
    }

    /// Whether the app bundle at `path` is Services Hub. A bundle with an
    /// Info.plist is decided by its CFBundleIdentifier alone (any name); a
    /// plist that cannot be read as one with that identifier is not ours. With
    /// no Info.plist (the app was deleted or moved, so the link dangles) only
    /// the name can say: `Services Hub.app`, `ServicesHub.app` or a copy of
    /// them (`Services Hub 2.app`, `Services Hub copy.app`, `Services Hub (1).app`).
    /// Anything else is someone else's.
    static func isServicesHubApp(_ path: String) -> Bool {
        let plist = (path as NSString).appendingPathComponent("Contents/Info.plist")
        var info = stat()
        if lstat(plist, &info) == 0 {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: plist)),
                  let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                  let dictionary = object as? [String: Any] else { return false }
            return dictionary["CFBundleIdentifier"] as? String == bundleIdentifier
        }
        return isServicesHubName((path as NSString).lastPathComponent)
    }

    static func isServicesHubName(_ appName: String) -> Bool {
        guard appName.hasSuffix(".app") else { return false }
        let words = appName.dropLast(4).split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard let first = words.first else { return false }
        var rest = words.dropFirst()
        if first == "Services" {
            guard rest.first == "Hub" else { return false }
            rest = rest.dropFirst()
        } else if first != "ServicesHub" {
            return false
        }
        // Finder and browsers add " copy", " 2" or " (1)".
        return rest.allSatisfy { word in
            word == "copy" || (!word.isEmpty && word.allSatisfy(\.isNumber))
                || (word.hasPrefix("(") && word.hasSuffix(")") && word.count > 2 && word.dropFirst().dropLast().allSatisfy(\.isNumber))
        }
    }

    private static func resolve(_ target: String, from directory: String) -> String {
        standardized(target.hasPrefix("/") ? target : (directory as NSString).appendingPathComponent(target))
    }

    /// Lexical clean-up only (`.`, `..`, double slashes); never follows links.
    static func standardized(_ path: String) -> String {
        var parts: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(String(part))
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    // MARK: Changes

    /// At launch: link when the path is free, or when it holds a broken link
    /// into a Services Hub app (the app was moved or deleted). Never when the
    /// user removed it, never over someone else's file. Never throws.
    @discardableResult
    func ensureAtLaunch() -> LaunchOutcome {
        guard helperExists else { return .noHelper }
        if removedByUser { return .keptRemoved }
        let current = state()
        switch current {
        case .installed:
            return .alreadyLinked
        case .missing:
            break
        case let .otherCopy(target):
            // A working link to another copy stays; a broken one is ours to fix.
            guard access(Self.resolve(target, from: binDirectory), F_OK) != 0 else { return .leftAlone(current) }
        case .foreignLink, .foreignFile:
            return .leftAlone(current)
        }
        do {
            try link(replacing: current)
            return .linked
        } catch let failure as Failure {
            return .failed(failure.message)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Settings › Reinstall and `services-hub cli install`: link this copy,
    /// replacing a link into any Services Hub app, and forget a removal.
    @discardableResult
    func install() throws -> State {
        guard helperExists else {
            throw Failure(kind: .noHelper, message: "Only the services-hub inside Services Hub.app can be linked; this copy is not (a development build?).")
        }
        let current = state()
        switch current {
        case .installed: break
        case .missing, .otherCopy: try link(replacing: current)
        case .foreignLink, .foreignFile: throw foreign()
        }
        try memory.setRemoved(false)
        return state()
    }

    /// Settings › Remove and `services-hub cli remove`: remove a link into a
    /// Services Hub app and remember that, so launches leave it removed.
    @discardableResult
    func remove() throws -> State {
        let current = state()
        switch current {
        case .installed, .otherCopy:
            guard unlink(linkPath) == 0 || errno == ENOENT else {
                throw Failure(kind: .failed, message: "Could not remove \(linkPath): \(String(cString: strerror(errno))).")
            }
        case .missing: break
        case .foreignLink, .foreignFile: throw foreign()
        }
        try memory.setRemoved(true)
        return state()
    }

    private func foreign() -> Failure {
        Failure(kind: .foreign, message: "\(linkPath) is not Services Hub's link (a file, folder or link to something else). It was left alone; move it away first.")
    }

    /// Creates `~/.local/bin` if needed, then the link. A free path uses
    /// symlink(2), which fails rather than replace anything that appeared in
    /// the meantime; a link of ours is replaced in one rename(2).
    private func link(replacing current: State) throws {
        guard let helperPath, helperExists else {
            throw Failure(kind: .noHelper, message: "This copy has no bundled helper to link.")
        }
        try makeBinDirectory()
        if current == .missing {
            guard symlink(helperPath, linkPath) == 0 else {
                if errno == EEXIST { throw foreign() }
                throw Failure(kind: .failed, message: "Could not create \(linkPath): \(String(cString: strerror(errno))).")
            }
            return
        }
        let temporary = (binDirectory as NSString).appendingPathComponent(".services-hub.\(getpid()).\(UUID().uuidString).tmp")
        guard symlink(helperPath, temporary) == 0 else {
            throw Failure(kind: .failed, message: "Could not create a link in \(binDirectory): \(String(cString: strerror(errno))).")
        }
        // Re-check just before replacing: never rename over a file that is not ours.
        let now = state()
        guard now.isOurs || now == .missing else {
            unlink(temporary)
            throw foreign()
        }
        guard rename(temporary, linkPath) == 0 else {
            let error = errno
            unlink(temporary)
            throw Failure(kind: .failed, message: "Could not replace \(linkPath): \(String(cString: strerror(error))).")
        }
    }

    private func makeBinDirectory() throws {
        var info = stat()
        if stat(binDirectory, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR else {
                throw Failure(kind: .failed, message: "\(binDirectory) exists and is not a folder.")
            }
            return
        }
        do {
            try FileManager.default.createDirectory(atPath: binDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o755])
        } catch {
            throw Failure(kind: .failed, message: "Could not create \(binDirectory): \(error.localizedDescription)")
        }
    }

    // MARK: PATH

    /// Whether `directory` is one of the folders in a `PATH` value.
    static func isOnPath(_ directory: String, path: String?) -> Bool {
        guard let path else { return false }
        let wanted = standardized(directory)
        return path.split(separator: ":").contains { !$0.isEmpty && standardized(String($0)) == wanted }
    }

    /// The marker the login-shell probe prints its `PATH` after, so anything
    /// the user's shell startup files print is ignored.
    static let pathMarker = "__SERVICES_HUB_PATH__="

    /// The `PATH` from the probe's output: the text after the last marker line.
    static func parseProbe(_ output: String) -> String? {
        output.split(whereSeparator: \.isNewline).last { $0.hasPrefix(pathMarker) }
            .map { String($0.dropFirst(pathMarker.count)) }
    }

    // MARK: Report

    /// `cli status|install|remove` and Settings: one description of the link.
    func report(state: State, onPath: Bool?) -> [String: ControlValue] {
        var target: ControlValue = .null
        switch state {
        case let .otherCopy(value), let .foreignLink(value): target = .string(value)
        default: break
        }
        return [
            "link": .string(linkPath), "state": .string(state.name), "target": target,
            "helper": helperExists ? helperPath.map(ControlValue.string) ?? .null : .null,
            "removedByUser": .bool(removedByUser),
            "onPath": onPath.map(ControlValue.bool) ?? .null,
        ]
    }
}

/// Whether the user removed the link (Settings › Remove, `cli remove`).
protocol CLILinkMemory {
    var removed: Bool { get }
    func setRemoved(_ removed: Bool) throws
}

/// A marker file, `~/.config/services-hub/cli-link-removed` (0600, folder
/// 0700), under the same home as the link: the app and the CLI share it, and a
/// scratch copy started with `SERVICES_HUB_HOME_DIRECTORY` never changes what
/// the real link remembers. Never follows a link at the marker's path.
struct FileCLILinkMemory: CLILinkMemory {
    let path: String

    init(home: String) {
        path = (home as NSString).appendingPathComponent(".config/services-hub/cli-link-removed")
    }

    var removed: Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    func setRemoved(_ removed: Bool) throws {
        var info = stat()
        let exists = lstat(path, &info) == 0
        if !removed {
            guard exists else { return }
            guard (info.st_mode & S_IFMT) == S_IFREG, unlink(path) == 0 || errno == ENOENT else {
                throw CLILink.Failure(kind: .failed, message: "Could not clear \(path).")
            }
            return
        }
        if exists {
            guard (info.st_mode & S_IFMT) == S_IFREG else {
                throw CLILink.Failure(kind: .failed, message: "\(path) exists and is not a regular file.")
            }
            return
        }
        let folder = (path as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw CLILink.Failure(kind: .failed, message: "Could not create \(folder): \(error.localizedDescription)")
        }
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 || errno == EEXIST else {
            throw CLILink.Failure(kind: .failed, message: "Could not write \(path): \(String(cString: strerror(errno))).")
        }
        if fd >= 0 { close(fd) }
    }
}

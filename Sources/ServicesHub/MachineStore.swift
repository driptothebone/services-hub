import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A machine this one shows (#28 phase 3): another computer running
/// `services-hub serve`, reached at an IP literal on the loopback, the local
/// network or Tailscale, with the token that computer's `pair` printed.
struct PairedMachine: Codable, Hashable, Identifiable {
    /// A public token derived from the name: `^[a-z][a-z0-9-]{0,31}$`.
    let id: String
    let name: String
    let address: String
    let port: Int
    let addedAt: String
}

/// `machines.json` in the config folder (0600 in a 0700 folder). It holds the
/// tokens this machine presents to the others, so it is never printed, and no
/// command shows a token once it has been stored.
struct MachineStore {
    static let fileName = "machines.json"
    static let schema = "services-hub-machines/1"
    static let maximumMachines = 32
    static let maximumBytes = 256 * 1024

    struct Entry: Codable, Equatable {
        let machine: PairedMachine
        let token: String
    }

    private struct File: Codable {
        let schema: String
        let machines: [Entry]
    }

    enum Failure: Error, Equatable {
        case invalidName, invalidAddress, invalidPort, invalidToken
        case duplicate, tooMany, notFound
        /// The file exists but cannot be read or trusted (loose permissions,
        /// a symlink, not this schema): nothing is overwritten.
        case unreadable
        case writeFailed
    }

    let directory: String
    var path: String { directory + "/" + Self.fileName }

    /// Everything stored; an absent file is an empty list.
    func entries() throws -> [Entry] {
        guard let data = try OwnerOnlyFiles.read(path, maximumBytes: Self.maximumBytes) else { return [] }
        guard let file = try? JSONDecoder().decode(File.self, from: data), file.schema == Self.schema else { throw Failure.unreadable }
        return file.machines
    }

    func machines() throws -> [PairedMachine] { try entries().map(\.machine) }

    @discardableResult
    func add(name: String, address: String, port: Int, token: String, now: Date = Date()) throws -> PairedMachine {
        guard Self.validName(name), let id = Self.id(for: name) else { throw Failure.invalidName }
        let host = PeerNetworkScope.normalized(address)
        guard PeerNetworkScope.classify(host) != nil else { throw Failure.invalidAddress }
        guard (1...65_535).contains(port) else { throw Failure.invalidPort }
        guard PeerToken.isWellFormed(token) else { throw Failure.invalidToken }
        var all = try entries()
        guard !all.contains(where: { $0.machine.id == id }) else { throw Failure.duplicate }
        guard all.count < Self.maximumMachines else { throw Failure.tooMany }
        let machine = PairedMachine(id: id, name: name, address: host, port: port, addedAt: PeerTime.string(now))
        all.append(Entry(machine: machine, token: token))
        try save(all)
        return machine
    }

    /// Removes by id or exact name; returns what was removed.
    @discardableResult
    func remove(_ idOrName: String) throws -> PairedMachine {
        var all = try entries()
        guard let index = all.firstIndex(where: { $0.machine.id == idOrName || $0.machine.name == idOrName }) else { throw Failure.notFound }
        let removed = all.remove(at: index).machine
        try save(all)
        return removed
    }

    private func save(_ all: [Entry]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        guard let data = try? encoder.encode(File(schema: Self.schema, machines: all)) else { throw Failure.writeFailed }
        guard OwnerOnlyFiles.write(data, to: path) else { throw Failure.writeFailed }
    }

    /// One plain line, 1–64 characters, nothing credential-shaped.
    static func validName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed == name && name.count <= 64 && ControlSafety.safeLabel(name)
    }

    /// `Build box 2` → `build-box-2`; nil when nothing usable is left.
    static func id(for name: String) -> String? {
        var slug = String(name.lowercased().map { ($0.isASCII && ($0.isLetter || $0.isNumber)) ? $0 : "-" })
        while slug.contains("--") { slug = slug.replacingOccurrences(of: "--", with: "-") }
        slug = String(slug.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(32))
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        guard let first = slug.unicodeScalars.first, CharacterSet.lowercaseLetters.contains(first) else { return nil }
        return slug
    }
}

/// Owner-only files: a 0700 folder (created if missing), 0600 files written
/// whole through a temporary file and a rename. A symlink, a file owned by
/// someone else or one readable by others is refused, never repaired.
enum OwnerOnlyFiles {
    static func ensureDirectory(_ path: String) -> Bool {
        var info = stat()
        if lstat(path, &info) == 0 {
            return (info.st_mode & S_IFMT) == S_IFDIR && info.st_uid == geteuid() && (info.st_mode & 0o077) == 0
        }
        guard errno == ENOENT else { return false }
        let parent = (path as NSString).deletingLastPathComponent
        if !parent.isEmpty && parent != path {
            try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        }
        return mkdir(path, 0o700) == 0 || (errno == EEXIST && ensureDirectory(path))
    }

    /// nil when the file does not exist; throws when it exists but is not a
    /// private regular file of this user or is too large.
    static func read(_ path: String, maximumBytes: Int) throws -> Data? {
        var info = stat()
        if lstat(path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw MachineStore.Failure.unreadable
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid(), (info.st_mode & 0o077) == 0,
              Int(info.st_size) <= maximumBytes,
              let data = FileManager.default.contents(atPath: path), data.count <= maximumBytes else {
            throw MachineStore.Failure.unreadable
        }
        return data
    }

    static func write(_ data: Data, to path: String) -> Bool {
        let directory = (path as NSString).deletingLastPathComponent
        guard ensureDirectory(directory) else { return false }
        let temporary = directory + "/." + (path as NSString).lastPathComponent + ".\(getpid()).tmp"
        unlink(temporary)
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        let written = data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let count = Glibcish.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
        let synced = fsync(fd) == 0
        close(fd)
        guard written, synced, rename(temporary, path) == 0 else { unlink(temporary); return false }
        return true
    }

    /// `write` is also a name in this scope's callers; bind the libc one.
    private enum Glibcish {
        #if canImport(Darwin)
        static let write: @convention(c) (Int32, UnsafeRawPointer?, Int) -> Int = Darwin.write
        #else
        static let write: @convention(c) (Int32, UnsafeRawPointer?, Int) -> Int = Glibc.write
        #endif
    }
}

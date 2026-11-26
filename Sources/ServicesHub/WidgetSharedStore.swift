import Foundation
import Darwin

/// The status payload the menu-bar app writes and the WidgetKit widget reads.
/// Shared via a plain file in `~/.config/services-hub/status.json` — deliberately
/// NOT an App Group container (those can't be created under self-signed/no-team
/// signing on macOS). The widget ships non-sandboxed so it can read this path.
///
/// This file is a member of BOTH the app and widget targets; keep it dependency-
/// free of app-only frameworks (Foundation + Darwin) so it compiles in the extension.
enum WidgetSharedStore {
    /// Test/runtime override used to keep scratch launches away from live config.
    /// Normal launches omit it and resolve the current macOS user's home directory.
    static var homeDirectoryURL: URL {
        ProcessInfo.processInfo.environment["SERVICES_HUB_HOME_DIRECTORY"]
            .flatMap { $0.isEmpty ? nil : $0 }
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
    }

    /// `~/.config/services-hub/status.json`, computed without any app-only type so
    /// the widget extension can resolve it independently.
    static var fileURL: URL {
        homeDirectoryURL
            .appendingPathComponent(".config/services-hub/status.json")
    }

    static func write(_ snapshot: ServiceStatusSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? PrivateFiles.atomicWrite(data, to: fileURL.path)
    }

    static func read() -> ServiceStatusSnapshot? {
        guard let data = PrivateFiles.boundedRead(fileURL.path, followSymlinks: false) else { return nil }
        return try? JSONDecoder().decode(ServiceStatusSnapshot.self, from: data)
    }
}

/// Descriptor-based writes: never follow a final symlink, never append through a
/// hard link, and create replacement state with private permissions before publish.
/// Kept here because the widget and the app share the same disk contract.
enum PrivateFiles {
    static let diagnosticLimit = 1_024 * 1_024

    private static func error() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno == 0 ? EIO : errno))
    }

    private static func openParent(_ path: String) throws -> (Int32, String) {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent().path
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw error() }
        return (fd, url.lastPathComponent)
    }

    /// Follow manifest symlinks deliberately, but never read a FIFO/device or grow
    /// memory without a cap. O_NONBLOCK makes opening a FIFO with no writer safe.
    static func boundedRead(_ path: String, maxBytes: Int = 1_024 * 1_024,
                            followSymlinks: Bool = true) -> Data? {
        guard maxBytes >= 0, maxBytes < Int.max, !path.utf8.contains(0) else { return nil }
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | (followSymlinks ? 0 : O_NOFOLLOW))
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0, info.st_size <= maxBytes else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = Darwin.read(fd, &buffer, min(buffer.count, maxBytes - data.count + 1))
            if count < 0 && errno == EINTR { continue }
            guard count >= 0, count <= maxBytes - data.count else { return nil }
            if count == 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
    }

    static func atomicWrite(_ data: Data, to path: String) throws {
        let (directory, name) = try openParent(path)
        defer { close(directory) }
        let temporary = ".services-hub-write-\(UUID().uuidString)"
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw error() }
        defer { close(fd); unlinkat(directory, temporary, 0) }
        guard fchmod(fd, 0o600) == 0 else { throw error() }
        try writeAll(data, to: fd)
        // renameat replaces the directory entry, not a symlink's destination.
        guard renameat(directory, temporary, directory, name) == 0 else { throw error() }
    }

    static func openLog(_ path: String) -> FileHandle? {
        guard let (directory, name) = try? openParent(path) else { return nil }
        defer { close(directory) }
        let fd = openat(directory, name, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1, fchmod(fd, 0o600) == 0 else {
            close(fd)
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Rotate only the exact regular private file currently held by the writer.
    /// renameat replaces the archive entry, never follows an archive symlink.
    static func rotateLog(_ path: String, matching fd: Int32) -> Bool {
        guard let (directory, name) = try? openParent(path) else { return false }
        defer { close(directory) }
        var held = stat(), entry = stat()
        guard fstat(fd, &held) == 0,
              fstatat(directory, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              held.st_dev == entry.st_dev, held.st_ino == entry.st_ino,
              entry.st_mode & S_IFMT == S_IFREG, entry.st_nlink == 1 else { return false }
        return renameat(directory, name, directory, name + ".1") == 0
    }

    static func appendDiagnostic(_ data: Data, to path: String) {
        guard let handle = openLog(path) else { return }
        defer { try? handle.close() }
        let fd = handle.fileDescriptor
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }
        defer { flock(fd, LOCK_UN) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return }
        let bounded = Data(data.suffix(diagnosticLimit))
        if info.st_size > diagnosticLimit - bounded.count {
            guard ftruncate(fd, 0) == 0 else { return }
        }
        try? writeAll(bounded, to: fd)
    }

    private static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                guard let address = bytes.baseAddress else { return }
                let written = Darwin.write(fd, address.advanced(by: offset), bytes.count - offset)
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { throw error() }
                offset += written
            }
        }
    }
}

/// A snapshot of every configured service's state, for the widget.
struct ServiceStatusSnapshot: Codable {
    var updatedAt: Date
    var rows: [Row]

    static let staleAfter: TimeInterval = 5 * 60
    static let heartbeatInterval: TimeInterval = 60
    var expiresAt: Date { updatedAt.addingTimeInterval(Self.staleAfter) }
    func isStale(at now: Date) -> Bool {
        let age = now.timeIntervalSince(updatedAt)
        return age < 0 || age >= Self.staleAfter
    }

    struct Row: Codable, Identifiable {
        var id: String
        var name: String
        var state: State
        var fault: String?
    }

    enum State: String, Codable {
        case running, failed, starting, stopping, off

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer().decode(String.self)
            self = State(rawValue: value) ?? .off
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            // The app and widget can be replaced at different moments. Keep the wire
            // vocabulary readable by the previous widget; the menu-bar app still shows
            // the richer transient Stopping state from CooperativeServiceState.
            try container.encode(self == .stopping ? State.running.rawValue : rawValue)
        }
    }
}

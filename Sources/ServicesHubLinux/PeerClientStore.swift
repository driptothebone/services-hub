// Linux only (#40): on macOS this file compiles to nothing, so plain
// `swift build` / `swift test` there build just the shared core.
#if os(Linux)
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// The clients this machine's `serve` answers (#28 phase 3): one entry per
/// `services-hub pair`, each with its own token. Only the token's SHA-256 is
/// kept, so a token is shown once and never again. Revoking keeps the entry
/// (marked revoked) so the list still says who had access.
///
/// `serve` reads this file on every request: a new pairing or a revoke takes
/// effect at once, without restarting it.
///
/// `pair` and `revoke` read, change and replace the whole file, and run in
/// separate CLI processes. Each holds an exclusive `flock` on a sibling lock
/// file (`paired-clients.lock`) from its read to its rename, so an older
/// snapshot can never be written over a newer one: a revoke that succeeded
/// stays revoked and two pairings both stay. `serve` only reads (the file is
/// replaced by a rename), so it takes no lock.
struct PeerClientStore {
    static let fileName = "paired-clients.json"
    static let schema = "services-hub-paired-clients/1"
    static let maximumClients = 64
    static let maximumBytes = 256 * 1024

    struct Client: Codable, Equatable {
        /// `c` + 8 hex characters; public, used to revoke.
        let id: String
        let name: String
        let createdAt: String
        var revokedAt: String?
        /// SHA-256 of the token, hex.
        let digest: String

        var revoked: Bool { revokedAt != nil }
    }

    private struct File: Codable {
        let schema: String
        let clients: [Client]
    }

    enum Failure: Error, Equatable {
        case invalidName, tooMany, notFound, unreadable, writeFailed
    }

    static let lockFileName = "paired-clients.lock"

    let directory: String
    var path: String { directory + "/" + Self.fileName }
    var lockPath: String { directory + "/" + Self.lockFileName }
    /// How long a writer waits for another writer before giving up (a holder
    /// normally keeps the lock for milliseconds).
    var lockTimeout: TimeInterval = 10
    /// Test seam: runs once the new snapshot is built and before it is saved,
    /// with the lock held.
    var beforeSave: (() -> Void)? = nil

    init(directory: String) { self.directory = directory }

    func clients() throws -> [Client] {
        let data: Data?
        do { data = try OwnerOnlyFiles.read(path, maximumBytes: Self.maximumBytes) } catch { throw Failure.unreadable }
        guard let data else { return [] }
        guard let file = try? JSONDecoder().decode(File.self, from: data), file.schema == Self.schema else { throw Failure.unreadable }
        return file.clients
    }

    /// A new client and its token. The token is returned once, here.
    func pair(name: String, now: Date = Date()) throws -> (client: Client, token: String) {
        guard MachineStore.validName(name) else { throw Failure.invalidName }
        return try locked {
            var all = try clients()
            guard all.filter({ !$0.revoked }).count < Self.maximumClients else { throw Failure.tooMany }
            let token = PeerToken.generate()
            var id: String
            // A random public id, unrelated to the token.
            repeat { id = "c" + PeerToken.hex((0..<4).map { _ in UInt8.random(in: .min ... .max) }) }
            while all.contains(where: { $0.id == id })
            let client = Client(id: id, name: name, createdAt: PeerTime.string(now), revokedAt: nil, digest: PeerToken.digest(token))
            all.append(client)
            beforeSave?()
            try save(all)
            return (client, token)
        }
    }

    /// Marks a client revoked; its token stops working on the next request.
    @discardableResult
    func revoke(_ id: String, now: Date = Date()) throws -> Client {
        try locked {
            var all = try clients()
            guard let index = all.firstIndex(where: { $0.id == id }) else { throw Failure.notFound }
            if all[index].revokedAt == nil { all[index].revokedAt = PeerTime.string(now) }
            beforeSave?()
            try save(all)
            return all[index]
        }
    }

    /// The live client this token belongs to. Every stored digest is compared
    /// in constant time, without stopping at the first match, so the time
    /// taken does not depend on which entry (if any) matches. A malformed
    /// token, an unreadable store or a revoked client is no client.
    func client(presenting token: String) -> Client? {
        guard PeerToken.isWellFormed(token), let all = try? clients() else { return nil }
        let digest = PeerToken.digest(token)
        var match: Client?
        for client in all {
            let equal = PeerToken.constantTimeEqual(client.digest, digest)
            if equal && !client.revoked && match == nil { match = client }
        }
        return match
    }

    /// Runs `body` holding the exclusive writer lock, so the read, the change
    /// and the replacing rename are one step across processes. The lock is an
    /// advisory `flock` on a private (0600, never followed through a symlink)
    /// file; it is released when the descriptor closes, also if this process
    /// dies. A wait longer than `lockTimeout` is a write failure, not a hang.
    private func locked<T>(_ body: () throws -> T) throws -> T {
        guard OwnerOnlyFiles.ensureDirectory(directory) else { throw Failure.writeFailed }
        let fd = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.writeFailed }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid(),
              (info.st_mode & 0o077) == 0 else { throw Failure.writeFailed }
        let deadline = Date().addingTimeInterval(lockTimeout)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, Date() < deadline else { throw Failure.writeFailed }
            usleep(5_000)
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }

    private func save(_ all: [Client]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        guard let data = try? encoder.encode(File(schema: Self.schema, clients: all)),
              OwnerOnlyFiles.write(data, to: path) else { throw Failure.writeFailed }
    }
}
#endif

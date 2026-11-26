import Foundation
import Darwin

/// App-only listener. Four workers maximum; idle clients expire within three
/// seconds. A lifetime flock prevents a second instance from unlinking a live socket.
final class ControlSocketServer {
    private let path: String
    private let expectedUID: uid_t
    private let handler: (ControlRequest) -> ControlEnvelope
    private let queue = DispatchQueue(label: "ServicesHub.control.accept")
    private let slots = DispatchSemaphore(value: 4)
    private var source: DispatchSourceRead?
    private var lockFD: Int32 = -1
    private var socketIdentity: (dev_t, ino_t)?

    init(path: String, expectedUID: uid_t = geteuid(), handler: @escaping (ControlRequest) -> ControlEnvelope) {
        self.path = path
        self.expectedUID = expectedUID
        self.handler = handler
    }
    func start() throws {
        try queue.sync {
            guard source == nil else { return }
            _ = try ControlSocket.address(path)
            let parent = (path as NSString).deletingLastPathComponent
            // Only create the final private directory, never an arbitrary tree.
            try ControlSocket.checkParents(parent)
            if mkdir(parent, 0o700) != 0 && errno != EEXIST { throw ControlFailure.refused }
            try ControlSocket.checkDirectory(path)
            let lock = open(parent + "/owner.lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard lock >= 0 else { throw ControlFailure.refused }
            var lockStat = stat()
            guard fstat(lock, &lockStat) == 0, lockStat.st_mode & S_IFMT == S_IFREG,
                  lockStat.st_uid == geteuid(), lockStat.st_mode & 0o777 == 0o600,
                  lockStat.st_nlink == 1, flock(lock, LOCK_EX | LOCK_NB) == 0 else {
                close(lock)
                throw ControlFailure.refused
            }
            var fd: Int32 = -1
            var bound = false
            do {
                var st = stat()
                if lstat(path, &st) == 0 {
                    try ControlSocket.checkSocket(path)
                    // The lock belongs to this protocol; never remove a listening
                    // foreign endpoint even if it did not acquire our lock.
                    let probe = try ControlSocket.descriptor()
                    let connected = try ControlSocket.withAddress(path) { connect(probe, $0, $1) }
                    let savedErrno = errno
                    close(probe)
                    guard connected != 0 && savedErrno == ECONNREFUSED else { throw ControlFailure.refused }
                    guard unlink(path) == 0 else { throw ControlFailure.refused }
                } else if errno != ENOENT { throw ControlFailure.refused }
                fd = try ControlSocket.descriptor()
                guard try ControlSocket.withAddress(path, { bind(fd, $0, $1) }) == 0 else { throw ControlFailure.refused }
                bound = true
                guard chmod(path, 0o600) == 0, listen(fd, 8) == 0 else { throw ControlFailure.refused }
                try ControlSocket.checkSocket(path)
                guard lstat(path, &st) == 0 else { throw ControlFailure.refused }
                socketIdentity = (st.st_dev, st.st_ino)
                lockFD = lock
                let listener = fd
                let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
                source.setEventHandler { [weak self] in self?.acceptClients(listener) }
                source.setCancelHandler { close(listener) }
                self.source = source
                source.resume()
            } catch {
                if fd >= 0 { close(fd) }
                if bound { unlink(path) }
                close(lock)
                throw error
            }
        }
    }
    func stop() {
        queue.sync {
            guard source != nil else { return }
            source?.cancel()
            source = nil
            var st = stat()
            if let identity = socketIdentity, lstat(path, &st) == 0,
               st.st_dev == identity.0, st.st_ino == identity.1 { unlink(path) }
            socketIdentity = nil
            if lockFD >= 0 { close(lockFD); lockFD = -1 }
        }
    }
    deinit { stop() }

    private func acceptClients(_ listener: Int32) {
        // Bound accept work too: a flood cannot starve stop() on this queue.
        for _ in 0..<16 {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            ControlSocket.configure(fd)
            guard slots.wait(timeout: .now()) == .success else { close(fd); continue }
            let slots = self.slots
            let handler = self.handler
            let expectedUID = self.expectedUID
            DispatchQueue.global(qos: .utility).async {
                defer { close(fd); slots.signal() }
                let until = ControlSocket.deadline()
                var command: String?
                let reply: ControlEnvelope
                do {
                    guard ControlSocket.peerAllowed(fd, expectedUID: expectedUID) else { throw ControlFailure.refused }
                    let data = try ControlSocket.receive(fd: fd, limit: ControlSocket.requestLimit, until: until)
                    guard let request = try? JSONDecoder().decode(ControlRequest.self, from: data) else { throw ControlFailure.malformed }
                    try request.validate()
                    command = request.command
                    reply = handler(request)
                } catch {
                    reply = .failure(command, error as? ControlFailure ?? .malformed)
                }
                if let data = try? JSONEncoder().encode(reply) {
                    if data.count <= ControlSocket.responseLimit {
                        try? ControlSocket.send(data, fd: fd, limit: ControlSocket.responseLimit, until: until)
                    } else if let failure = try? JSONEncoder().encode(ControlEnvelope.failure(command, .tooLarge)) {
                        try? ControlSocket.send(failure, fd: fd, limit: ControlSocket.responseLimit, until: until)
                    }
                }
            }
        }
    }
}

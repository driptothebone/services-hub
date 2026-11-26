import Foundation
import Darwin

/// One newline-delimited JSON request/reply per connection. No TCP transport.
enum ControlSocket {
    static let requestLimit = 8 * 1024
    static let responseLimit = 1024 * 1024
    static let seconds: Double = 3
    static func deadline() -> UInt64 { DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1_000_000_000) }

    static func address(_ path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        guard path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else { throw ControlFailure.refused }
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { bytes in
            bytes.copyBytes(from: Array(path.utf8) + [0])
        }
        return addr
    }
    static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) throws -> T {
        var addr = try address(path)
        return withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
    static func descriptor() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ControlFailure.notRunning }
        configure(fd)
        return fd
    }
    static func configure(_ fd: Int32) {
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
    }
    static func peerAllowed(_ fd: Int32, expectedUID: uid_t = geteuid()) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == expectedUID
    }
    /// Reject symlinks in every component; system /tmp and /var aliases are not
    /// special-cased. Tests should use their canonical, private scratch directory.
    static func checkParents(_ path: String) throws {
        guard path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { throw ControlFailure.refused }
        var current = ""
        for component in path.split(separator: "/").dropLast() {
            current += "/" + component
            var st = stat()
            guard lstat(current, &st) == 0 else {
                if errno == ENOENT { throw ControlFailure.notRunning }
                throw ControlFailure.refused
            }
            guard st.st_mode & S_IFMT == S_IFDIR,
                  st.st_uid == geteuid() || st.st_uid == 0,
                  st.st_mode & 0o022 == 0 || (st.st_uid == 0 && st.st_mode & S_ISVTX != 0)
            else { throw ControlFailure.refused }
        }
    }
    static func checkDirectory(_ path: String) throws {
        try checkParents(path)
        let parent = (path as NSString).deletingLastPathComponent
        var st = stat()
        guard lstat(parent, &st) == 0, st.st_mode & S_IFMT == S_IFDIR,
              st.st_uid == geteuid(), st.st_mode & 0o777 == 0o700 else { throw ControlFailure.refused }
    }
    static func checkSocket(_ path: String) throws {
        try checkDirectory(path)
        var st = stat()
        guard lstat(path, &st) == 0 else {
            if errno == ENOENT { throw ControlFailure.notRunning }
            throw ControlFailure.refused
        }
        guard st.st_mode & S_IFMT == S_IFSOCK, st.st_uid == geteuid(), st.st_mode & 0o777 == 0o600 else { throw ControlFailure.refused }
    }
    static func wait(_ fd: Int32, events: Int16, until: UInt64) throws {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < until else { throw ControlFailure.timeout }
            var item = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&item, 1, Int32(min((until - now) / 1_000_000 + 1, 3000)))
            if result > 0 { return }
            if result == 0 { throw ControlFailure.timeout }
            if errno != EINTR { throw ControlFailure.malformed }
        }
    }
    static func send(_ data: Data, fd: Int32, limit: Int, until: UInt64) throws {
        guard data.count <= limit, !data.contains(10) else { throw ControlFailure.tooLarge }
        let frame = data + Data([10])
        var offset = 0
        while offset < frame.count {
            try wait(fd, events: Int16(POLLOUT), until: until)
            let count = frame.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!.advanced(by: offset), frame.count - offset, 0) }
            if count > 0 { offset += count }
            else if count < 0 && [EAGAIN, EINTR].contains(errno) { continue }
            else { throw ControlFailure.malformed }
        }
    }
    static func receive(fd: Int32, limit: Int, until: UInt64) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            try wait(fd, events: Int16(POLLIN), until: until)
            let count = recv(fd, &buffer, buffer.count, 0)
            if count < 0 && [EAGAIN, EINTR].contains(errno) { continue }
            guard count > 0 else { throw ControlFailure.malformed }
            data.append(contentsOf: buffer.prefix(count))
            if let newline = data.firstIndex(of: 10) {
                guard newline <= limit, newline == data.count - 1 else { throw ControlFailure.tooLarge }
                return data.prefix(newline)
            }
            guard data.count <= limit else { throw ControlFailure.tooLarge }
        }
    }
    static func call(_ request: ControlRequest, path: String) throws -> ControlEnvelope {
        try request.validate()
        _ = try address(path)
        try checkSocket(path)
        let fd = try descriptor()
        defer { close(fd) }
        let until = deadline()
        let result = try withAddress(path) { connect(fd, $0, $1) }
        if result != 0 {
            guard errno == EINPROGRESS else { throw ControlFailure.notRunning }
            try wait(fd, events: Int16(POLLOUT), until: until)
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout.size(ofValue: error))
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 else { throw ControlFailure.notRunning }
        }
        guard peerAllowed(fd) else { throw ControlFailure.refused }
        try send(JSONEncoder().encode(request), fd: fd, limit: requestLimit, until: until)
        let data = try receive(fd: fd, limit: responseLimit, until: until)
        guard let reply = try? JSONDecoder().decode(ControlEnvelope.self, from: data) else { throw ControlFailure.malformed }
        if reply.command == nil, reply.error == .refused { throw ControlFailure.refused }
        return try reply.validated(for: request)
    }
}

import Darwin
import Foundation

/// One newline-delimited JSON request and response per connection. Blocking
/// socket IO stays on GCD threads, outside the pod's cooperative executor.
final class ControlSocket: Sendable {
    let path: String
    private let descriptor: Int32
    private let identity: stat
    private let capacity = DispatchSemaphore(value: 16)
    // Long-running editor processes must leave room for resize, status and shutdown.
    private let streamCapacity = DispatchSemaphore(value: 12)

    init(path: String) throws {
        self.path = path
        var address = sockaddr_un()
        let length = MemoryLayout.size(ofValue: address.sun_path)
        try require(path.utf8.count < length, "private work path is too long for a Unix socket")
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw posix("socket") }
        var bound: stat?
        do {
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
                throw posix("fcntl")
            }
            let addressLength = socklen_t(address.sun_len)
            let rc = withUnsafePointer(to: &address) { addr in
                addr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, addressLength)
                }
            }
            guard rc == 0 else { throw posix("bind \(path)") }
            bound = try metadata(path)
            guard chmod(path, 0o600) == 0 && Darwin.listen(fd, 16) == 0 else { throw posix("listen") }
            self.identity = bound!
            self.descriptor = fd
        } catch {
            Darwin.close(fd)
            if let bound { Self.unlinkOwned(path, bound) }
            throw error
        }
    }

    deinit {
        Darwin.close(descriptor)
        Self.unlinkOwned(path, identity)
    }

    private static func unlinkOwned(_ path: String, _ owned: stat) {
        if let info = try? metadata(path), info.st_dev == owned.st_dev && info.st_ino == owned.st_ino {
            _ = unlink(path)
        }
    }

    func serve(_ supervisor: Supervisor, until done: AsyncStream<Void>, finish: @escaping @Sendable () -> Void) async {
        let reader = DispatchSource.makeReadSource(
            fileDescriptor: descriptor, queue: .init(label: "pod.control.accept"))
        let closed = AsyncStream<Void>.makeStream()
        reader.setCancelHandler { closed.continuation.finish() }
        reader.setEventHandler {
            while true {
                let fd = Darwin.accept(self.descriptor, nil, nil)
                guard fd >= 0 else {
                    if errno == EINTR { continue }
                    if errno != EWOULDBLOCK && errno != EAGAIN { finish() }
                    return
                }
                guard self.capacity.wait(timeout: .now()) == .success else {
                    Darwin.close(fd)
                    continue
                }
                DispatchQueue.global().async {
                    do {
                        let request = try Self.readRequest(fd)
                        let handles: StreamHandles?
                        if request.op == "stream-exec" {
                            guard self.streamCapacity.wait(timeout: .now()) == .success else {
                                throw Failure("all pod exec streams are in use")
                            }
                            do {
                                Self.send(Reply(), fd)
                                handles = try StreamHandles(receiving: fd)
                            } catch {
                                self.streamCapacity.signal()
                                throw error
                            }
                        } else {
                            handles = nil
                        }
                        Task {
                            let reply: Reply
                            if let handles {
                                reply = await supervisor.streamExec(request, handles: handles, control: fd)
                            } else {
                                reply = await supervisor.request(request)
                            }
                            DispatchQueue.global().async {
                                Self.send(reply, fd)
                                Darwin.close(fd)
                                if handles != nil { self.streamCapacity.signal() }
                                self.capacity.signal()
                                if request.op == "stop" { finish() }
                            }
                        }
                    } catch {
                        Self.send(Reply(error: error), fd)
                        Darwin.close(fd)
                        self.capacity.signal()
                    }
                }
            }
        }
        reader.activate()
        for await _ in done { break }
        reader.cancel()
        for await _ in closed.stream {}
    }

    private static func readRequest(_ fd: Int32) throws -> Request {
        var uid: uid_t = 0
        var gid: gid_t = 0
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        var enabled: Int32 = 1
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { throw Failure("invalid control socket peer") }
        guard
            fcntl(fd, F_SETFL, 0) == 0 && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0
                && setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled)))
                    == 0
                && setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
                    == 0
                && setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
                    == 0
        else {
            throw posix("configure control socket")
        }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while data.count <= 1024 * 1024 {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw Failure("incomplete or timed out control request") }
            if let lf = chunk[..<n].firstIndex(of: 10) {
                data.append(contentsOf: chunk[..<lf])
                try require(data.count <= 1024 * 1024, "control request too large")
                return try JSONDecoder().decode(Request.self, from: data)
            }
            data.append(contentsOf: chunk[..<n])
        }
        throw Failure("control request too large")
    }

    static func send(_ reply: Reply, _ fd: Int32) {
        guard var data = try? JSONEncoder().encode(reply) else { return }
        data.append(10)
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let n = Darwin.write(fd, bytes.baseAddress! + offset, bytes.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return }
                offset += n
            }
        }
    }
}

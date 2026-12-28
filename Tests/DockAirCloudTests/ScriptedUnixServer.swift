import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

struct ScriptedReply: Sendable {
    let status: String
    let body: Data
    let contentType: String

    init(status: String, body: String = "", contentType: String = "application/json") {
        self.status = status
        self.body = Data(body.utf8)
        self.contentType = contentType
    }
}

struct RecordedUnixRequest: Sendable {
    let method: String
    let path: String
    let body: Data
    let head: String
}

/// A minimal blocking HTTP/1.1 server over a private Unix socket.
///
/// It serves requests one at a time until ``stop()``. Returning `nil` from the
/// handler closes the connection after reading the request without sending a
/// single response byte, which simulates an ambiguous transport failure.
final class ScriptedUnixServer: @unchecked Sendable {
    enum ServerError: Error {
        case socketPathTooLong
        case posix(operation: String, code: Int32)
    }

    let socketPath: String
    private let directoryPath: String
    private let listenFD: Int32
    private let handler: @Sendable (RecordedUnixRequest, Int) -> ScriptedReply?
    private let stateLock = NSLock()
    private var recorded: [RecordedUnixRequest] = []
    private var stopped = false
    private let finished = DispatchGroup()

    var requests: [RecordedUnixRequest] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return recorded
    }

    init(handler: @escaping @Sendable (RecordedUnixRequest, Int) -> ScriptedReply?) throws {
        let listener = try Self.makeListener()
        self.listenFD = listener.fd
        self.directoryPath = listener.directory
        self.socketPath = listener.socketPath
        self.handler = handler
        start()
    }

    func stop() {
        stateLock.lock()
        if stopped {
            stateLock.unlock()
            return
        }
        stopped = true
        stateLock.unlock()
        finished.wait()
        close(listenFD)
        _ = unlink(socketPath)
        _ = rmdir(directoryPath)
    }

    private var isStopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }

    private func start() {
        finished.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { finished.leave() }
            acceptLoop()
        }
    }

    private static var streamType: Int32 {
        #if canImport(Darwin)
            return SOCK_STREAM
        #else
            return Int32(SOCK_STREAM.rawValue)
        #endif
    }

    private static var sendFlags: Int32 {
        #if canImport(Darwin)
            return 0
        #else
            return Int32(MSG_NOSIGNAL)
        #endif
    }

    private static func makeListener() throws -> (fd: Int32, directory: String, socketPath: String) {
        let directory = "/tmp/dac-" + String(UUID().uuidString.prefix(8)).lowercased()
        guard mkdir(directory, 0o700) == 0 else {
            throw ServerError.posix(operation: "mkdir", code: errno)
        }
        let socketPath = directory + "/s"
        let fd = socket(AF_UNIX, streamType, 0)
        guard fd >= 0 else {
            let code = errno
            _ = rmdir(directory)
            throw ServerError.posix(operation: "socket", code: code)
        }

        var address = sockaddr_un()
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd)
            _ = rmdir(directory)
            throw ServerError.socketPathTooLong
        }
        address.sun_family = sa_family_t(AF_UNIX)
        #if canImport(Darwin)
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: pathBytes)
            buffer[pathBytes.count] = 0
        }

        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let code = errno
            close(fd)
            _ = rmdir(directory)
            throw ServerError.posix(operation: "bind", code: code)
        }
        guard chmod(socketPath, 0o600) == 0 else {
            let code = errno
            _ = unlink(socketPath)
            close(fd)
            _ = rmdir(directory)
            throw ServerError.posix(operation: "chmod", code: code)
        }
        guard listen(fd, 8) == 0 else {
            let code = errno
            _ = unlink(socketPath)
            close(fd)
            _ = rmdir(directory)
            throw ServerError.posix(operation: "listen", code: code)
        }
        return (fd, directory, socketPath)
    }

    private func acceptLoop() {
        var descriptor = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
        while !isStopped {
            descriptor.revents = 0
            let pollResult = poll(&descriptor, 1, 50)
            if pollResult < 0 {
                if errno == EINTR { continue }
                return
            }
            if pollResult == 0 { continue }
            guard (Int32(descriptor.revents) & Int32(POLLIN)) != 0 else { continue }

            var clientAddress = sockaddr_un()
            var clientLength = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddress) { pointer -> Int32 in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &clientLength)
                }
            }
            guard clientFD >= 0 else { continue }
            serve(clientFD: clientFD)
            close(clientFD)
        }
    }

    private func serve(clientFD: Int32) {
        #if canImport(Darwin)
            var noSigPipe: Int32 = 1
            _ = setsockopt(
                clientFD,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &noSigPipe,
                socklen_t(MemoryLayout<Int32>.size)
            )
        #endif
        guard let request = readRequest(fd: clientFD) else { return }
        stateLock.lock()
        recorded.append(request)
        let index = recorded.count
        stateLock.unlock()
        guard let reply = handler(request, index) else { return }
        writeAll(fd: clientFD, data: responseData(for: reply))
    }

    private func receive(from fd: Int32) -> Data? {
        var buffer = [UInt8](repeating: 0, count: 4096)
        var waitedMilliseconds = 0
        while waitedMilliseconds < 2000 {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pollResult = poll(&descriptor, 1, 50)
            if pollResult < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if pollResult == 0 {
                waitedMilliseconds += 50
                continue
            }
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return recv(fd, base, raw.count, 0)
            }
            if count > 0 {
                return Data(buffer[0..<count])
            }
            if count < 0 && errno == EINTR { continue }
            return nil
        }
        return nil
    }

    private func readRequest(fd: Int32) -> RecordedUnixRequest? {
        let separator = Data("\r\n\r\n".utf8)
        var data = Data()
        var headerRange: Range<Data.Index>?
        var expectedLength: Int?
        while true {
            if data.count > 1_048_576 { return nil }
            if headerRange == nil, let range = data.range(of: separator) {
                headerRange = range
                let head = String(decoding: data[data.startIndex..<range.lowerBound], as: UTF8.self)
                let contentLength = Self.contentLength(inHead: head) ?? 0
                expectedLength = range.upperBound + max(0, contentLength)
            }
            if let headerRange, let expectedLength, data.count >= expectedLength {
                let head = String(decoding: data[data.startIndex..<headerRange.lowerBound], as: UTF8.self)
                let requestLine = head.components(separatedBy: "\r\n").first ?? ""
                let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
                guard parts.count >= 2 else { return nil }
                let bodyEnd = min(expectedLength, data.endIndex)
                let body = data.subdata(in: headerRange.upperBound..<bodyEnd)
                return RecordedUnixRequest(
                    method: String(parts[0]),
                    path: String(parts[1]),
                    body: body,
                    head: head
                )
            }
            guard let chunk = receive(from: fd) else { return nil }
            data.append(chunk)
        }
    }

    private static func contentLength(inHead head: String) -> Int? {
        for line in head.components(separatedBy: "\r\n").dropFirst() {
            let pieces = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pieces.count == 2 else { continue }
            let name = pieces[0].trimmingCharacters(in: .whitespaces).lowercased()
            if name == "content-length" {
                return Int(pieces[1].trimmingCharacters(in: .whitespaces))
            }
        }
        return nil
    }

    private func responseData(for reply: ScriptedReply) -> Data {
        var head = "HTTP/1.1 \(reply.status)\r\n"
        head += "Content-Type: \(reply.contentType)\r\n"
        head += "Content-Length: \(reply.body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var data = Data(head.utf8)
        data.append(reply.body)
        return data
    }

    private func writeAll(fd: Int32, data: Data) {
        let bytes = [UInt8](data)
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return send(fd, base.advanced(by: offset), bytes.count - offset, Self.sendFlags)
            }
            if written > 0 {
                offset += written
                continue
            }
            if written < 0 && errno == EINTR { continue }
            return
        }
    }
}

enum CloudTestFixtures {
    static let validConfigJSON = """
        {
          "cpus": { "boot_vcpus": 2, "max_vcpus": 2 },
          "memory": { "size": 536870912 },
          "payload": { "kernel": "/opt/dockair-cloud-test/vmlinux", "cmdline": "console=ttyS0" },
          "console": { "mode": "Off" },
          "serial": { "mode": "Off" }
        }
        """
}

func makeConfigFile(_ json: String) throws -> (directory: URL, file: URL) {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("dockair-cloud-tests-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let file = directory.appendingPathComponent("config.json")
    try Data(json.utf8).write(to: file)
    return (directory, file)
}

func makeTestDirectory() throws -> String {
    let directory = "/tmp/dac-v-" + String(UUID().uuidString.prefix(8)).lowercased()
    try FileManager.default.createDirectory(
        atPath: directory,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
    )
    return directory
}

import Darwin
import Foundation

private let logChunk = 32 * 1024

private func ioError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

/// A small collector runs independently of the gateway. The stock runtime retains the two
/// pipe writers and continues feeding the journal if the gateway exits or is replaced.
/// Each append is a single write: Docker header, payload, then a 4-byte length for backward tail scans.
public func collectWorkloadLogs() throws {
    var inputs = [
        pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0),
        pollfd(fd: STDERR_FILENO, events: Int16(POLLIN), revents: 0),
    ]
    var payload = [UInt8](repeating: 0, count: logChunk)
    var outputInfo = stat()
    guard fstat(STDOUT_FILENO, &outputInfo) == 0 && outputInfo.st_mode & S_IFMT == S_IFREG else {
        throw invalid("collector needs a log file")
    }
    while inputs.contains(where: { $0.fd >= 0 }) {
        if poll(&inputs, 2, -1) < 0 {
            if errno == EINTR { continue }
            throw ioError()
        }
        for i in inputs.indices where inputs[i].revents != 0 {
            let size = read(inputs[i].fd, &payload, payload.count)
            if size == 0 {
                inputs[i].fd = -1
                continue
            }
            if size < 0 {
                if errno == EINTR { continue }
                throw ioError()
            }
            var frame = Data([UInt8(i + 1), 0, 0, 0])
            var length = UInt32(size).bigEndian
            withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
            frame.append(contentsOf: payload.prefix(size))
            withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
            let boundary = lseek(STDOUT_FILENO, 0, SEEK_END)
            guard boundary >= 0 else { throw ioError() }
            let written = frame.withUnsafeBytes { buffer in
                var result = Darwin.write(STDOUT_FILENO, buffer.baseAddress, buffer.count)
                while result < 0 && errno == EINTR {
                    result = Darwin.write(STDOUT_FILENO, buffer.baseAddress, buffer.count)
                }
                return result
            }
            guard written == frame.count else {
                if written > 0 { _ = ftruncate(STDOUT_FILENO, boundary) }
                throw POSIXError(.EIO)
            }
        }
    }
}

enum WorkloadLog {
    struct Capture {
        let stdout: FileHandle
        let stderr: FileHandle
        func close() {
            try? stdout.close()
            try? stderr.close()
        }
    }

    static func path(directory: String, id: String) throws -> String {
        guard id.utf8.count == 64 && id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw invalid("invalid container log ID")
        }
        return directory + "/logs/" + id
    }

    static func capture(directory: String, id: String, executable: String) async throws -> Capture {
        try privateDirectory(directory + "/logs")
        let name = try path(directory: directory, id: id)
        let fd = open(name, O_APPEND | O_CREAT | O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ioError() }
        let journal = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? journal.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
            info.st_uid == getuid()
        else { throw invalid("invalid container log file") }
        let deadline = ContinuousClock.now + .seconds(2)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK else { throw ioError() }
            guard ContinuousClock.now < deadline else { throw conflict("previous log collector is still draining") }
            try await Task.sleep(for: .milliseconds(10))
        }
        let stdout = Pipe()
        let stderr = Pipe()
        let collector = Process()
        collector.executableURL = URL(fileURLWithPath: executable)
        collector.arguments = ["_collect-logs"]
        collector.environment = [:]
        collector.standardInput = stdout.fileHandleForReading
        collector.standardError = stderr.fileHandleForReading
        collector.standardOutput = journal
        try collector.run()
        try stdout.fileHandleForReading.close()
        try stderr.fileHandleForReading.close()
        return Capture(stdout: stdout.fileHandleForWriting, stderr: stderr.fileHandleForWriting)
    }

    static func remove(directory: String, id: String) {
        if let path = try? path(directory: directory, id: id) { _ = unlink(path) }
    }
}

struct ContainerLogChunk {
    let stream: UInt8
    let data: Data
}

/// One independent file cursor per HTTP reader. An open cursor survives container removal.
final class ContainerLogReader: @unchecked Sendable {
    let handle: FileHandle
    let separated: Bool
    private var skip = 0
    private var snapshotEnd: UInt64?

    init(handle: FileHandle, separated: Bool) {
        self.handle = handle
        self.separated = separated
    }

    static func journal(directory: String, id: String) throws -> ContainerLogReader {
        let path = try WorkloadLog.path(directory: directory, id: id)
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ioError() }
        return ContainerLogReader(handle: FileHandle(fileDescriptor: fd, closeOnDealloc: true), separated: true)
    }

    func writerActive() throws -> Bool {
        guard separated else { return false }
        if flock(handle.fileDescriptor, LOCK_SH | LOCK_NB) == 0 {
            _ = flock(handle.fileDescriptor, LOCK_UN)
            return false
        }
        if errno == EWOULDBLOCK { return true }
        throw ioError()
    }

    private func length(_ bytes: Data) throws -> Int {
        guard bytes.count == 4 else { throw APIError(500, "incomplete container log length") }
        let size = bytes.reduce(0) { ($0 << 8) | Int($1) }
        guard (1...logChunk).contains(size) else { throw APIError(500, "invalid container log length") }
        return size
    }

    func next() async throws -> ContainerLogChunk? {
        if let snapshotEnd, try handle.offset() >= snapshotEnd { return nil }
        if !separated {
            let count: Int
            if let snapshotEnd {
                count = Int(min(UInt64(logChunk), try snapshotEnd - handle.offset()))
            } else {
                count = logChunk
            }
            let data = try await readChunk(handle, count: count)
            return data.isEmpty ? nil : ContainerLogChunk(stream: 1, data: data)
        }
        return try frame()
    }

    private func frame() throws -> ContainerLogChunk? {
        guard let header = try handle.read(upToCount: 8), !header.isEmpty else { return nil }
        guard header.count == 8, [1, 2].contains(header[0]), header[1..<4].allSatisfy({ $0 == 0 }) else {
            throw APIError(500, "invalid container log header")
        }
        let lengthBytes = header.suffix(4)
        let size = try length(lengthBytes)
        guard let body = try handle.read(upToCount: size + 4), body.count == size + 4,
            body.suffix(4) == lengthBytes
        else { throw APIError(500, "incomplete container log record") }
        let data = body[skip..<size]
        skip = 0
        return ContainerLogChunk(stream: header[0], data: Data(data))
    }

    func seek(lines: Int?, snapshot: Bool = false) throws {
        if snapshot { snapshotEnd = try handle.seekToEnd() }
        guard separated, let lines else {
            return try seekTail(handle, lines: lines, snapshotEnd: snapshotEnd)
        }
        var end = try snapshotEnd ?? handle.seekToEnd()
        if lines == 0 { return }
        var seen = 0
        var finalByte = true
        while end > 0 {
            guard end >= 12 else { throw APIError(500, "invalid container log offset") }
            try handle.seek(toOffset: end - 4)
            let size = try length(handle.read(upToCount: 4) ?? Data())
            guard end >= UInt64(size + 12) else { throw APIError(500, "invalid container log record size") }
            let begin = end - UInt64(size + 12)
            try handle.seek(toOffset: begin)
            guard let chunk = try frame() else { throw APIError(500, "missing container log record") }
            for index in chunk.data.indices.reversed() {
                if !finalByte && chunk.data[index] == 10 { seen += 1 }
                finalByte = false
                if seen == lines {
                    if index + 1 < size {
                        try handle.seek(toOffset: begin)
                        skip = index + 1
                    }
                    return
                }
            }
            end = begin
        }
        try handle.seek(toOffset: 0)
    }
}

extension ContainerRecord {
    func hasStreamLog(for native: JSON) -> Bool {
        guard let streamLogStart else { return false }
        return streamLogStart == native["status"]["startedDate"].optionalString
    }
}

extension Gateway {
    func logReader(_ record: ContainerRecord, native: JSON) async throws -> ContainerLogReader {
        if record.hasStreamLog(for: native) {
            return try ContainerLogReader.journal(directory: store.directory, id: record.id)
        }
        return ContainerLogReader(handle: try await runtime.logs(record.runtimeName), separated: false)
    }
}

extension ContainerLogReader {
    func copy(
        to output: HTTPOutput, stdout: Bool, stderr: Bool, tty: Bool,
        keepFollowing: @Sendable () async throws -> Bool
    ) async throws {
        func send(_ chunk: ContainerLogChunk) async throws {
            guard chunk.stream == 1 ? stdout : stderr else { return }
            if tty { try await output.write(chunk.data) } else { try await output.frame(chunk.stream, chunk.data) }
        }
        while true {
            try Task.checkCancellation()
            if let chunk = try await next() {
                try await send(chunk)
                continue
            }
            if try await !keepFollowing() {
                // The writer could have appended between our first EOF and the state check.
                while let chunk = try await next() {
                    try Task.checkCancellation()
                    try await send(chunk)
                }
                return
            }
            try await Task.sleep(for: .milliseconds(30))
        }
    }
}

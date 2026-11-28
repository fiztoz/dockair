import Darwin
import Foundation
import NIOCore

/// Docker hijacks the socket after the HTTP handshake. Stdin is unframed;
/// output is multiplexed for ordinary processes and raw for terminals.
struct DuplexConnection: Sendable {
    let output: HTTPOutput
    let input: AsyncThrowingStream<Data, any Error>
    let continuation: AsyncThrowingStream<Data, any Error>.Continuation

    init(channel: any Channel) {
        output = HTTPOutput(channel: channel, raw: true)
        (input, continuation) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingOldest(32))
    }

    func bridge(
        console: ConsoleSession?, detachKeys: [UInt8], closeStdin: Bool, closeOnDisconnect: Bool = false,
        sendOutput: @escaping @Sendable (HTTPOutput) async throws -> Void
    ) async throws {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                var iterator = input.makeAsyncIterator()
                var escape = DetachSequence(keys: detachKeys)
                while true {
                    try Task.checkCancellation()
                    output.channel.read()
                    guard let data = try await iterator.next() else {
                        if let console {
                            try await console.write(escape.pending)
                            if closeStdin { await console.closeInput() }
                        }
                        return false
                    }
                    guard let console else { continue }
                    let (bytes, detached) = escape.consume(data)
                    try await console.write(bytes)
                    if detached { return true }
                }
            }
            group.addTask {
                try await sendOutput(output)
                return true
            }
            defer { group.cancelAll() }
            // The output task can be a process blocked on stdin. Send EOF before joining it.
            do {
                while let done = try await group.next() {
                    if done { break }
                }
            } catch {
                if closeOnDisconnect { await console?.closeInput() }
                throw error
            }
            if closeOnDisconnect { await console?.closeInput() }
        }
    }
}

/// Confined to the channel event loop; reads are requested by the stdin consumer.
final class RawHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    let connection: DuplexConnection
    let task: Task<Void, Never>?
    init(connection: DuplexConnection, task: Task<Void, Never>?) {
        self.connection = connection
        self.task = task
    }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        while buffer.readableBytes > 0 {
            let data = Data(buffer.readBytes(length: min(buffer.readableBytes, 32768))!)
            if case .dropped = connection.continuation.yield(data) {
                connection.continuation.finish(throwing: APIError(413, "stdin buffer exceeded"))
                context.close(promise: nil)
                return
            }
        }
    }
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? ChannelEvent, event == .inputClosed {
            connection.continuation.finish()
        }
        context.fireUserInboundEventTriggered(event)
    }
    func channelInactive(context: ChannelHandlerContext) {
        connection.continuation.finish()
        task?.cancel()
        context.fireChannelInactive()
    }
    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        connection.continuation.finish(throwing: error)
        task?.cancel()
        context.close(promise: nil)
    }
}

/// A container's stdin pipe survives individual attachments. Output stays with
/// Apple's persistent logger, so disconnecting or stopping DockAir cannot break it.
actor ConsoleSession {
    private let input: ConsoleInput?
    let terminalID: String?
    private var inputClosed = false
    private var bootstrapped = false
    private var process: (any RuntimeProcess)?
    private var size: (height: UInt16, width: UInt16)?
    private let writes = MutationGate()
    private(set) var finished = false
    private(set) var failure: String?

    init(openStdin: Bool, size: JSON = .null, persistentDirectory: String? = nil, recovering: String? = nil) throws {
        if openStdin, let persistentDirectory {
            let id = recovering ?? newID()
            input = try ConsoleInput(directory: persistentDirectory, id: id, recovering: recovering != nil)
            terminalID = id
        } else {
            input = openStdin ? ConsoleInput() : nil
            terminalID = nil
        }
        if let input {
            let fd = input.fileHandleForWriting.fileDescriptor
            guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else { throw POSIXError(.EIO) }
            guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0 else { throw POSIXError(.EIO) }
        }
        if size.array.count == 2, size.array[0].int > 0, size.array[1].int > 0 {
            self.size = (UInt16(size.array[0].int), UInt16(size.array[1].int))
        }
    }
    var stdin: FileHandle? { input?.fileHandleForReading }
    var started: Bool { process != nil }
    var acceptsInput: Bool { input != nil && !inputClosed && !finished }

    func connected(_ process: any RuntimeProcess) async {
        self.process = process
        bootstrapped = true
        try? input?.fileHandleForReading?.close()
        if let size { try? await process.resize(height: size.height, width: size.width) }
    }
    func resize(height: UInt16, width: UInt16) async throws {
        guard !finished else { throw conflict("process is not running") }
        size = (height, width)
        if let process { try await process.resize(height: height, width: width) }
    }
    func write(_ data: Data) async throws {
        guard !data.isEmpty, let input else { return }
        await writes.acquire()
        defer { writes.release() }
        var offset = 0
        while offset < data.count {
            try Task.checkCancellation()
            guard !inputClosed, !finished else { throw conflict("process stdin is closed") }
            let count = data.withUnsafeBytes {
                Darwin.write(
                    input.fileHandleForWriting.fileDescriptor, $0.baseAddress!.advanced(by: offset), data.count - offset
                )
            }
            if count > 0 {
                offset += count
                continue
            }
            if count < 0 && errno == EINTR { continue }
            guard count < 0 && errno == EAGAIN else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    func closeInput() {
        guard !inputClosed else { return }
        inputClosed = true
        try? input?.fileHandleForWriting.close()
    }
    func finish(error: (any Error)? = nil, preservingTerminal: Bool = false) {
        finished = true
        failure = error.map { String(describing: $0) }
        closeInput()
        if !bootstrapped { try? input?.fileHandleForReading?.close() }
        if !preservingTerminal { input?.remove() }
        process = nil
    }
}

struct DetachSequence {
    let keys: [UInt8]
    private(set) var pending = Data()
    mutating func consume(_ data: Data) -> (Data, Bool) {
        guard !keys.isEmpty else { return (data, false) }
        var output = Data()
        for byte in data {
            pending.append(byte)
            while !keys.starts(with: pending) {
                output.append(pending.removeFirst())
            }
            if pending.count == keys.count {
                pending.removeAll()
                return (output, true)
            }
        }
        return (output, false)
    }
}

func parseDetachKeys(_ value: String) throws -> [UInt8] {
    if value.isEmpty { return [16, 17] }
    guard value.utf8.count <= 128 else { throw invalid("detachKeys is too long") }
    return try value.split(separator: ",", omittingEmptySubsequences: false).map { part in
        if part.utf8.count == 1, let byte = part.utf8.first, (32...126).contains(byte) { return byte }
        if part.hasPrefix("ctrl-"), part.utf8.count == 6, let byte = part.utf8.last {
            if (97...122).contains(byte) { return byte - 96 }
            if byte == 64 { return 0 }
            if (91...95).contains(byte) { return byte - 64 }
            if byte == 44 { return 28 }
        }
        throw invalid("invalid detachKeys sequence")
    }
}

func terminalSize(_ request: Request) throws -> (height: UInt16, width: UInt16) {
    guard let height = UInt16(request.value("h")), let width = UInt16(request.value("w")), height > 0, width > 0 else {
        throw invalid("terminal height and width must be 1–65535")
    }
    return (height, width)
}

func validateConsoleSize(_ console: JSON) throws {
    guard console.array.count == 2,
        console.array.allSatisfy({
            if case .integer(let size) = $0 { return (0...65535).contains(size) }
            return false
        })
    else { throw invalid("ConsoleSize must contain two nonnegative terminal dimensions (0–65535)") }
}

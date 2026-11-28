import Containerization
import Darwin
import Foundation
import PodStdio

/// Each request gets one private pipe to wake readers/writers still waiting
/// on the Docker client when it disconnects or the command exits.
final class StreamInterrupt: @unchecked Sendable {
    let wake: FileHandle
    private let lock = NSLock()
    private var sender: FileHandle?

    init() throws {
        var fds = [Int32](repeating: -1, count: 2)
        guard pipe(&fds) == 0 else { throw posix("exec stop pipe") }
        wake = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
        sender = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
        for fd in fds {
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw posix("exec stop pipe flags") }
        }
    }

    func finish() { lock.withLock { sender = nil } }

    func wait(_ handle: FileHandle, _ events: Int16) throws {
        var polls = [
            pollfd(fd: handle.fileDescriptor, events: events, revents: 0),
            pollfd(fd: wake.fileDescriptor, events: Int16(POLLIN), revents: 0),
        ]
        while poll(&polls, 2, -1) < 0 {
            if errno != EINTR { throw posix("poll exec stream") }
        }
        try require(polls[1].revents == 0, "exec client disconnected")
    }
}

struct StreamInput: ReaderStream {
    let handle: FileHandle
    let interrupt: StreamInterrupt

    func stream() -> AsyncStream<Data> {
        // Pull the next chunk only when the SDK has written the previous one.
        AsyncStream(unfolding: {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    var data = [UInt8](repeating: 0, count: 16 * 1024)
                    do {
                        while true {
                            try interrupt.wait(handle, Int16(POLLIN))
                            let n = Darwin.read(handle.fileDescriptor, &data, data.count)
                            if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                            continuation.resume(returning: n > 0 ? Data(data.prefix(n)) : nil)
                            return
                        }
                    } catch {
                        continuation.resume(returning: nil)
                    }
                }
            }
        })
    }
}

final class StreamOutput: Writer, @unchecked Sendable {
    private let handle: FileHandle
    private let interrupt: StreamInterrupt
    private let lock = NSLock()
    private var failed = false

    init(_ handle: FileHandle, _ interrupt: StreamInterrupt) {
        self.handle = handle
        self.interrupt = interrupt
    }

    func write(_ data: Data) throws {
        do {
            try data.withUnsafeBytes { buffer in
                var written = 0
                while written < buffer.count {
                    try interrupt.wait(handle, Int16(POLLOUT))
                    let n = Darwin.write(
                        handle.fileDescriptor, buffer.baseAddress! + written, min(512, buffer.count - written))
                    if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                    guard n > 0 else { throw posix("write exec output") }
                    written += n
                }
            }
        } catch {
            lock.withLock { failed = true }
            throw error
        }
    }

    func close() throws {}
    var delivered: Bool { lock.withLock { !failed } }
}

struct StreamHandles: Sendable {
    let interrupt: StreamInterrupt
    let input: StreamInput
    let output: StreamOutput
    let errors: StreamOutput

    init(receiving fd: Int32) throws {
        let interrupt = try StreamInterrupt()
        var fds = [Int32](repeating: -1, count: 3)
        guard pod_receive_stdio(fd, &fds) == 0 else { throw posix("receive exec handles") }
        let handles = fds.map { FileHandle(fileDescriptor: $0, closeOnDealloc: true) }
        self.interrupt = interrupt
        self.input = StreamInput(handle: handles[0], interrupt: interrupt)
        self.output = StreamOutput(handles[1], interrupt)
        self.errors = StreamOutput(handles[2], interrupt)
    }
}

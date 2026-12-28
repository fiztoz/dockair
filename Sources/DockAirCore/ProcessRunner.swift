import Darwin
import Foundation
import Synchronization

public struct CommandResult: Sendable {
    public let code: Int32
    public let stdout: Data, stderr: Data
}
public struct CommandError: Error, Sendable, CustomStringConvertible {
    public let code: Int32
    public let description: String
}

/// Runs command-line clients with bounded output, deadlines and cancellation.
public struct ProcessRunner: Sendable {
    // Swift 6.3 needs a shared reference for the lock captured by both pipe readers and cancellation.
    private final class StopRequest: Sendable {
        let asked = Mutex(false)
    }

    public let binary: String
    public let environment: [String: String]?
    /// For a program that deletes its own files after SIGTERM: how long it may take to end before it is killed.
    /// Any other program is killed at once.
    public let grace: Duration?
    public init(binary: String, environment: [String: String]? = nil, grace: Duration? = nil) {
        self.binary = binary
        self.environment = environment
        self.grace = grace
    }
    public func run(_ arguments: [String], timeout: Duration = .seconds(30), stdin: FileHandle? = nil) async throws
        -> CommandResult
    {
        let captured = Mutex((stdout: Data(), stderr: Data()))
        let code = try await stream(arguments, timeout: timeout, stdin: stdin) { stream, data in
            try captured.withLock { buffers in
                guard buffers.stdout.count + buffers.stderr.count <= (8 << 20) - data.count else {
                    throw APIError(502, "command output exceeds 8 MiB")
                }
                if stream == 1 { buffers.stdout.append(data) } else { buffers.stderr.append(data) }
            }
        }
        return captured.withLock { CommandResult(code: code, stdout: $0.stdout, stderr: $0.stderr) }
    }
    public func checked(_ arguments: [String], timeout: Duration = .seconds(30), stdin: FileHandle? = nil) async throws
        -> Data
    {
        let result = try await run(arguments, timeout: timeout, stdin: stdin)
        guard result.code == 0 else {
            throw CommandError(code: result.code, description: String(decoding: result.stderr, as: UTF8.self))
        }
        return result.stdout
    }
    public func stream(
        _ arguments: [String], timeout: Duration? = .seconds(1800), stdin: FileHandle? = nil,
        output: @escaping @Sendable (UInt8, Data) async throws -> Void
    ) async throws -> Int32 {
        try await withTimeout(timeout) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: try executablePath(binary))
            process.arguments = arguments
            process.environment = environment
            process.standardInput = stdin ?? FileHandle.nullDevice
            let stdout = Pipe()
            let stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr
            let (termination, continuation) = AsyncStream.makeStream(
                of: Int32.self, bufferingPolicy: .bufferingOldest(1))
            process.terminationHandler = { child in
                continuation.yield(
                    child.terminationReason == .exit ? child.terminationStatus : 128 + child.terminationStatus)
                continuation.finish()
            }
            defer {
                try? stdout.fileHandleForReading.close()
                try? stderr.fileHandleForReading.close()
                try? stdout.fileHandleForWriting.close()
                try? stderr.fileHandleForWriting.close()
                continuation.finish()
            }
            let request = StopRequest()
            @Sendable func stop() {
                let first = request.asked.withLock { asked in
                    guard process.isRunning, !asked else { return false }
                    asked = true
                    return true
                }
                guard first else { return }
                kill(process.processIdentifier, grace == nil ? SIGKILL : SIGTERM)
                guard let grace else { return }
                Task.detached {
                    try? await Task.sleep(for: grace)
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
            @Sendable func forward(_ number: UInt8, _ handle: FileHandle) async throws -> Int32? {
                do { try await pump(handle) { try await output(number, $0) } } catch {
                    stop()
                    // A closed pipe would end the program before it has deleted its files.
                    if grace != nil { while try await !readChunk(handle).isEmpty {} }
                    throw error
                }
                return nil
            }
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try process.run()
                try stdout.fileHandleForWriting.close()
                try stderr.fileHandleForWriting.close()
                if Task.isCancelled { stop() }
                return try await withThrowingTaskGroup(of: Int32?.self) { group in
                    group.addTask { try await forward(1, stdout.fileHandleForReading) }
                    group.addTask { try await forward(2, stderr.fileHandleForReading) }
                    group.addTask { await termination.first(where: { _ in true }) }
                    var code: Int32 = -1
                    do { for try await result in group { if let result { code = result } } } catch {
                        stop()
                        group.cancelAll()
                        throw error
                    }
                    try Task.checkCancellation()
                    return code
                }
            } onCancel: {
                stop()
            }
        }
    }
}

public func executablePath(_ executable: String) throws -> String {
    if executable.contains("/") {
        let path = URL(fileURLWithPath: executable).standardizedFileURL.path
        guard FileManager.default.isExecutableFile(atPath: path) else { throw invalid("executable not found: \(path)") }
        return path
    }
    for directory in (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin")
        .split(separator: ":")
    {
        let path = String(directory) + "/" + executable
        if FileManager.default.isExecutableFile(atPath: path) { return path }
    }
    throw invalid("executable not found: \(executable)")
}

public struct DeadlineExceeded: Error, Sendable {}
public func withTimeout<T: Sendable>(_ duration: Duration?, operation: @escaping @Sendable () async throws -> T)
    async throws -> T
{
    guard let duration else { return try await operation() }
    return try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: operation)
        group.addTask {
            try await Task.sleep(for: duration)
            throw DeadlineExceeded()
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

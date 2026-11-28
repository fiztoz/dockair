import Darwin
import Foundation
import Synchronization
import Testing

@testable import DockAirCore

/// Starts a read and waits for it within a bound. A stalled read returns nil instead of
/// hanging the suite; its task finishes once the caller closes the stalled streams.
private func boundedRead(_ handle: FileHandle, within limit: Duration = .seconds(5)) async throws -> Data? {
    let outcome = Mutex<Result<Data, any Error>?>(nil)
    Task {
        do {
            let data = try await readChunk(handle)
            outcome.withLock { $0 = .success(data) }
        } catch {
            outcome.withLock { $0 = .failure(error) }
        }
    }
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
        if let result = outcome.withLock({ $0 }) { return try result.get() }
        try await Task.sleep(for: .milliseconds(5))
    }
    return nil
}

/// GCD runs at most 64 constrained workers per process. Idle exec, attach, log and process
/// pumps must not hold them, or a stream with data waits for an unrelated stream to end.
@Test func readChunkServesALivePipeWhileManyOthersAreIdle() async throws {
    let idle = (0..<100).map { _ in Pipe() }
    let readers = idle.map { pipe in Task { try await readChunk(pipe.fileHandleForReading) } }
    try await Task.sleep(for: .milliseconds(300))
    let live = Pipe()
    try live.fileHandleForWriting.write(contentsOf: Data("ready".utf8))
    let data = try await boundedRead(live.fileHandleForReading)
    for pipe in idle { try pipe.fileHandleForWriting.close() }
    for reader in readers { #expect(try await reader.value.isEmpty) }
    #expect(data.map { String(decoding: $0, as: UTF8.self) } == "ready")
}

@Test func readChunkReturnsAvailableBytesThenEndOfStreamForPipesAndFiles() async throws {
    let pipe = Pipe()
    try pipe.fileHandleForWriting.write(contentsOf: Data("partial".utf8))
    #expect(try await boundedRead(pipe.fileHandleForReading) == Data("partial".utf8))
    try pipe.fileHandleForWriting.close()
    #expect(try await boundedRead(pipe.fileHandleForReading) == Data())

    // A Dispatch read source never fires at the end of a regular file.
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let path = directory + "/payload"
    try Data("file-bytes".utf8).write(to: URL(fileURLWithPath: path))
    let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
    defer { try? file.close() }
    #expect(try await boundedRead(file) == Data("file-bytes".utf8))
    #expect(try await boundedRead(file) == Data())
}

@Test func readChunkWaitsOnANonblockingPipeInsteadOfFailing() async throws {
    let pipe = Pipe()
    let descriptor = pipe.fileHandleForReading.fileDescriptor
    #expect(fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK) == 0)
    let writer = Task {
        try await Task.sleep(for: .milliseconds(100))
        try pipe.fileHandleForWriting.write(contentsOf: Data("later".utf8))
    }
    #expect(try await boundedRead(pipe.fileHandleForReading) == Data("later".utf8))
    try await writer.value
    try pipe.fileHandleForWriting.close()
}

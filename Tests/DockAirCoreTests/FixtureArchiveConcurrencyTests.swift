import Foundation
import Testing

@testable import DockAirCore

/// Writer ends of the fixture pipes. Only writer ends are closed here: a reader
/// sees EOF when its writer closes, never from its own handle.
private final class FixtureArchiveWriters: @unchecked Sendable {
    private let lock = NSLock()
    private var handles: [Int: FileHandle]
    private var forced = false
    private var finished = false

    init(_ writerEnds: [FileHandle]) {
        handles = [:]
        for (index, handle) in writerEnds.enumerated() { handles[index] = handle }
    }

    /// True when the watchdog had to close a writer, which means a reader was
    /// still blocked and the fixture never let the producing task run.
    var didForce: Bool {
        lock.lock()
        defer { lock.unlock() }
        return forced
    }

    /// Writing and closing under the same lock the watchdog takes keeps a byte
    /// from being written to a handle the watchdog already closed.
    func write(_ payload: Data, at index: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = handles.removeValue(forKey: index) else { return }
        try? handle.write(contentsOf: payload)
        try? handle.close()
    }

    /// Bounded release: a blocked reader still gets EOF, so a regressed fixture
    /// fails on `didForce` instead of hanging the whole suite.
    func release() {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, !handles.isEmpty else { return }
        forced = true
        for handle in handles.values { try? handle.close() }
        handles.removeAll()
    }

    func finish() {
        lock.lock()
        defer { lock.unlock() }
        finished = true
        for handle in handles.values { try? handle.close() }
        handles.removeAll()
    }
}

/// The archive branch used to drain fixture stdin with a synchronous `readToEnd()`
/// on the actor's cooperative worker, while the writer that feeds that pipe can
/// only run on that same executor. More concurrent archives than workers then
/// blocked every worker in one call (`phase2-swift-hang.sample`).
@Test func archiveUploadsDrainPipesWithoutStallingCooperativeWorkers() async throws {
    let payload = Data("dockair-archive-upload".utf8)
    let readers = min(128, max(32, ProcessInfo.processInfo.activeProcessorCount * 2))
    #expect(readers > ProcessInfo.processInfo.activeProcessorCount)

    var runtimes: [FixtureRuntime] = []
    var pipes: [(reader: FileHandle, writer: FileHandle)] = []
    for _ in 0..<readers {
        let runtime = FixtureRuntime()
        await runtime.archiveResult("concurrency", data: Data("archive-ok".utf8))
        // Own pipe per runtime: one stuck reader cannot mask another's writer.
        let pipe = Pipe()
        runtimes.append(runtime)
        pipes.append((pipe.fileHandleForReading, pipe.fileHandleForWriting))
    }

    let writers = FixtureArchiveWriters(pipes.map(\.writer))
    let watchdog = DispatchWorkItem { writers.release() }
    defer {
        watchdog.cancel()
        writers.finish()
        for pipe in pipes { try? pipe.reader.close() }
    }

    try await withThrowingTaskGroup(of: Void.self) { group in
        for index in 0..<readers {
            let runtime = runtimes[index]
            let reader = pipes[index].reader
            group.addTask {
                let code = try await runtime.execute(
                    "archive",
                    request: ["Cmd": .strings(["/bin/sh", "-c", "true", "dockair-archive-concurrency"])],
                    stdin: reader, started: { _ in }, output: { _, _ in })
                #expect(code == 0)
            }
        }
        for index in 0..<readers {
            group.addTask {
                // A cooperative worker blocked in a synchronous read never yields,
                // so this sleep cannot resume until the fixture stops blocking it.
                try await Task.sleep(for: .milliseconds(25))
                writers.write(payload, at: index)
            }
        }
        // Measure a stall once all producers have been scheduled. A parallel suite can spend
        // several seconds scheduling unrelated tests. Success still requires every byte.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 10, execute: watchdog)
        try await group.waitForAll()
    }

    #expect(writers.didForce == false)
    for runtime in runtimes { #expect(await runtime.archiveUploads == [payload]) }
}

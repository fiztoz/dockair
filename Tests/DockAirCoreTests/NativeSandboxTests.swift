import Foundation
import Synchronization
import Testing

@testable import DockAirCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeSandboxCancellation() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let file = directory + "/main.py"
    try Data("import time\nprint('sandbox-started', flush=True)\ntime.sleep(60)\n".utf8)
        .write(to: URL(fileURLWithPath: file))
    let runtime = try await NativeRuntime()
    // Warm image preparation so the short deadline exercises a running guest.
    try await runtime.pull("python:3.12-alpine", platform: "linux/arm64")
    let before = Set(try await runtime.containers().map { $0["id"].string })
    let started = Mutex(false)
    let begin = ContinuousClock.now
    await #expect(throws: DeadlineExceeded.self) {
        _ = try await runtime.sandbox(
            file: file, image: "python:3.12-alpine", memory: 268_435_456, cpus: 1, timeout: .seconds(2)
        ) { _, data in
            if String(decoding: data, as: UTF8.self).contains("sandbox-started") {
                started.withLock { $0 = true }
            }
        }
    }
    #expect(started.withLock { $0 }, "pre-pull python:3.12-alpine so this check reaches guest execution")
    #expect(ContinuousClock.now - begin < .seconds(10))

    let (ready, continuation) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingOldest(1))
    let execution = Task {
        defer { continuation.finish() }
        return try await runtime.sandbox(
            file: file, image: "python:3.12-alpine", memory: 268_435_456, cpus: 1, timeout: .seconds(30)
        ) { _, data in
            if String(decoding: data, as: UTF8.self).contains("sandbox-started") {
                continuation.yield(true)
            }
        }
    }
    let observed: Bool?
    do {
        observed = try await withTimeout(.seconds(15)) { await ready.first(where: { $0 }) }
    } catch {
        execution.cancel()
        _ = try? await execution.value
        throw error
    }
    execution.cancel()
    #expect(observed == true)
    await #expect(throws: CancellationError.self) { _ = try await execution.value }
    let after = Set(try await runtime.containers().map { $0["id"].string })
    #expect(after.subtracting(before).filter { $0.hasPrefix("dockair-sandbox-") }.isEmpty)
}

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
    // Cache the image, but allow the deadline to expire during VM startup:
    // the execution budget includes creation and native calls can finish after cancellation.
    try await runtime.pull("python:3.12-alpine", platform: "linux/arm64")
    let before = Set(try await runtime.containers().map { $0["id"].string })
    let begin = ContinuousClock.now
    await #expect(throws: DeadlineExceeded.self) {
        _ = try await runtime.sandbox(
            file: file, image: "python:3.12-alpine", memory: 268_435_456, cpus: 1, timeout: .seconds(2)
        ) { _, _ in }
    }
    #expect(ContinuousClock.now - begin < .seconds(10))
    let afterDeadline = Set(try await runtime.containers().map { $0["id"].string })
    #expect(afterDeadline.subtracting(before).filter { $0.hasPrefix("dockair-sandbox-") }.isEmpty)

    // Separately prove cancellation of a running guest by waiting for its output.
    let (ready, continuation) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingOldest(1))
    let output = Mutex(Data())
    let execution = Task {
        defer { continuation.finish() }
        return try await runtime.sandbox(
            file: file, image: "python:3.12-alpine", memory: 268_435_456, cpus: 1, timeout: .seconds(30)
        ) { _, data in
            let started = output.withLock {
                $0.append(data)
                return String(decoding: $0, as: UTF8.self).contains("sandbox-started")
            }
            if started {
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

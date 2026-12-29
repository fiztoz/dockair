import Foundation
import Synchronization
import Testing

@testable import DockAirCore

private struct Stalled: Error {}

@Test func progressDeadlineRefreshesBeforeClaimingAStall() {
    let time = Mutex((ContinuousClock.now, SuspendingClock.now))
    let state = ProgressDeadlineState { time.withLock { $0 } }
    func advance(_ amount: Duration) {
        time.withLock { $0 = ($0.0 + amount, $0.1 + amount) }
    }
    let limit = Duration.seconds(3)
    for _ in 0..<40 {
        advance(.milliseconds(100))
        #expect(!state.finishIfStalled(limit: limit))
        state.progressed()
    }
    // Progress wins even at the boundary if it acquired the lock before the watchdog.
    advance(limit)
    state.progressed()
    #expect(!state.finishIfStalled(limit: limit))
    advance(limit)
    #expect(state.finishIfStalled(limit: limit))
    #expect(!state.finishIfStalled(limit: limit))
    #expect(!state.finish())
}

@Test func progressDeadlineFailsOnlyAfterProgressStops() async throws {
    let value = try await withProgressDeadline(idle: .seconds(3), poll: .milliseconds(50), stalled: Stalled()) {
        progressed in
        progressed()
        return 42
    }
    #expect(value == 42)
    // An operation that never reports progress, and ignores cancellation like an XPC request, fails
    // with the stall error long before it would have finished.
    let started = ContinuousClock.now
    await #expect(throws: Stalled.self) {
        try await withProgressDeadline(idle: .milliseconds(500), poll: .milliseconds(50), stalled: Stalled()) {
            _ in
            await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + 60) { resume.resume() }
            }
            return 0
        }
    }
    #expect(ContinuousClock.now - started < .seconds(30))
    // Errors from the operation pass through unchanged.
    await #expect(throws: CancellationError.self) {
        try await withProgressDeadline(idle: .seconds(30), stalled: Stalled()) { _ in throw CancellationError() }
    }
}

/// The limit must neither end a pull whose connection survived a long sleep, nor wait five minutes for a dead one.
@Test(arguments: [(299, 299, false), (300, 300, true), (3600, 5, false), (3600, 30, true)])
func progressDeadlineAllowsForSleep(total: Int, awake: Int, stalled: Bool) {
    #expect(hasStalled(idle: (.seconds(total), .seconds(awake)), limit: .seconds(300)) == stalled)
}

@Test func progressDeadlinePassesCancellationOn() async throws {
    let deleted = Mutex(false)
    let waiting = Task {
        try await withProgressDeadline(
            idle: .seconds(60), poll: .milliseconds(50), cleanup: .seconds(30), stalled: Stalled()
        ) { _ in
            do { try await Task.sleep(for: .seconds(60)) } catch {
                // Deleting a partial download takes a moment, and the caller must wait for it.
                await Task.detached { try? await Task.sleep(for: .milliseconds(300)) }.value
                deleted.withLock { $0 = true }
                throw error
            }
        }
    }
    waiting.cancel()
    await #expect(throws: CancellationError.self) { try await waiting.value }
    #expect(deleted.withLock { $0 })
}

/// Apple's service finishes a pull whatever happens to its caller. A gateway that stops must not wait for that.
@Test func progressDeadlineLeavesWorkThatIgnoresCancellation() async throws {
    let started = ContinuousClock.now
    let waiting = Task {
        try await withProgressDeadline(
            idle: .seconds(60), poll: .milliseconds(50), cleanup: .milliseconds(200), stalled: Stalled()
        ) { _ in
            await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + 60) { resume.resume() }
            }
        }
    }
    waiting.cancel()
    await #expect(throws: CancellationError.self) { try await waiting.value }
    #expect(ContinuousClock.now - started < .seconds(30))
}

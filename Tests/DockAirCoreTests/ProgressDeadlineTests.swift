import Foundation
import Testing

@testable import DockAirCore

private struct Stalled: Error {}

/// Budgets are wide because the full suite runs under heavy CPU load: only the ordering matters.
@Test func progressDeadlineFailsOnlyAfterProgressStops() async throws {
    // Steady progress for longer than the idle limit returns the value.
    let value = try await withProgressDeadline(idle: .seconds(3), poll: .milliseconds(50), stalled: Stalled()) {
        progressed in
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(100))
            progressed()
        }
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

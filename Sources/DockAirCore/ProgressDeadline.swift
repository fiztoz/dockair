import Foundation

/// How long an image pull may go without reporting progress before DockAir gives up.
let pullStallLimit: Duration = .seconds(300)

/// Runs `operation` and fails with `stalled()` once it has reported no progress for `idle`.
/// Apple's image pull is one XPC request with no timeout. On 2026-11-29 it twice waited for
/// hours after a registry stream stalled: no bytes arrived while the service kept answering
/// other requests. Docker clients set no timeout either, so `docker pull`, `docker compose up`
/// and `devcontainer up` hung with it. Giving up lets the client retry, which starts a fresh
/// download. The native request cannot be cancelled; it is left to finish or fail on its own.
/// Other operations are cancelled, also when the caller is. They get `cleanup` to delete their files, but a
/// cancelled caller, such as a gateway that stops, does not wait longer than that.
func withProgressDeadline<T: Sendable>(
    idle: Duration, poll: Duration = .seconds(1), cleanup: Duration = .seconds(5),
    stalled: @autoclosure @escaping @Sendable () -> any Error,
    _ operation: @escaping @Sendable (_ progressed: @escaping @Sendable () -> Void) async throws -> T
) async throws -> T {
    let state = ProgressDeadlineState()
    let work = Task { try await operation { state.progressed() } }
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            Task {
                let result = await work.result
                if state.finish() { continuation.resume(with: result) }
            }
            Task {
                while !state.isFinished {
                    try? await Task.sleep(for: min(poll, idle))
                    if state.finishIfStalled(limit: idle) {
                        work.cancel()
                        continuation.resume(throwing: stalled())
                    }
                    if state.wasCancelled(before: .now - cleanup), state.finish() {
                        continuation.resume(throwing: CancellationError())
                    }
                }
            }
        }
    } onCancel: {
        state.cancel()
        work.cancel()
    }
}

/// Time that the Mac slept counts too, because few connections outlive it and a retry then helps at once. But the
/// Mac must also have been awake for 30 seconds since the last data, in case the connection did.
func hasStalled(idle: (total: Duration, awake: Duration), limit: Duration) -> Bool {
    idle.total >= limit && idle.awake >= min(limit, .seconds(30))
}

final class ProgressDeadlineState: @unchecked Sendable {
    typealias Sample = (total: ContinuousClock.Instant, awake: SuspendingClock.Instant)
    private let lock = NSLock()
    private let now: @Sendable () -> Sample
    private var last: Sample

    init(now: @escaping @Sendable () -> Sample = { (.now, .now) }) {
        self.now = now
        last = now()
    }

    private var cancelled: ContinuousClock.Instant?
    private var finished = false
    var isFinished: Bool { lock.withLock { finished } }
    // Never claim a timeout using an idle sample taken before a concurrent progress report.
    func finishIfStalled(limit: Duration) -> Bool {
        lock.withLock {
            guard !finished else { return false }
            let current = now()
            let idle = (current.total - last.total, current.awake - last.awake)
            guard hasStalled(idle: idle, limit: limit) else { return false }
            finished = true
            return true
        }
    }
    func progressed() { lock.withLock { last = now() } }
    func cancel() { lock.withLock { cancelled = .now } }
    func wasCancelled(before instant: ContinuousClock.Instant) -> Bool {
        lock.withLock { cancelled.map { $0 < instant } ?? false }
    }
    /// True for the one caller that may resume the continuation.
    func finish() -> Bool {
        lock.withLock {
            defer { finished = true }
            return !finished
        }
    }
}

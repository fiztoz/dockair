import Foundation

/// How long an Apple image pull may go without reporting progress before DockAir gives up.
let pullStallLimit: Duration = .seconds(300)

/// Runs `operation` and fails with `stalled()` once it has reported no progress for `idle`.
/// Apple's image pull is one XPC request with no timeout. On 2026-11-29 it twice waited for
/// hours after a registry stream stalled: no bytes arrived while the service kept answering
/// other requests. Docker clients set no timeout either, so `docker pull`, `docker compose up`
/// and `devcontainer up` hung with it. Giving up lets the client retry, which starts a fresh
/// download. The native request cannot be cancelled; it is left to finish or fail on its own.
func withProgressDeadline<T: Sendable>(
    idle: Duration, poll: Duration = .seconds(5), stalled: @autoclosure @escaping @Sendable () -> any Error,
    _ operation: @escaping @Sendable (_ progressed: @escaping @Sendable () -> Void) async throws -> T
) async throws -> T {
    let state = ProgressDeadlineState()
    return try await withCheckedThrowingContinuation { continuation in
        let work = Task {
            do {
                let value = try await operation { state.progressed() }
                if state.finish() { continuation.resume(returning: value) }
            } catch {
                if state.finish() { continuation.resume(throwing: error) }
            }
        }
        Task {
            while !state.isFinished {
                try? await Task.sleep(for: min(poll, idle))
                if state.idleTime >= idle, state.finish() {
                    work.cancel()
                    continuation.resume(throwing: stalled())
                }
            }
        }
    }
}

private final class ProgressDeadlineState: @unchecked Sendable {
    private let lock = NSLock()
    private var last = ContinuousClock.now
    private var finished = false
    var isFinished: Bool { lock.withLock { finished } }
    var idleTime: Duration { lock.withLock { ContinuousClock.now - last } }
    func progressed() { lock.withLock { last = .now } }
    /// True for the one caller that may resume the continuation.
    func finish() -> Bool {
        lock.withLock {
            defer { finished = true }
            return !finished
        }
    }
}

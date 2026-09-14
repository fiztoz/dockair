import Foundation
import NIOCore
import Synchronization

/// Socket closure cancels a request, but native work may finish later. Retain
/// both lifetimes so no response can schedule work after event-loop shutdown.
final class HTTPConnections: Sendable {
    private struct State {
        var closing = false
        var channels: [ObjectIdentifier: any Channel] = [:]
        var tasks: [UUID: Task<Void, Never>] = [:]
        var waiters: [CheckedContinuation<Void, Never>] = []

        mutating func drainedWaiters() -> [CheckedContinuation<Void, Never>] {
            guard closing, channels.isEmpty, tasks.isEmpty else { return [] }
            defer { waiters.removeAll() }
            return waiters
        }
    }
    private let state = Mutex(State())
    private let maxConnections: Int

    init(maxConnections: Int = .max) { self.maxConnections = maxConnections }

    func register(_ channel: any Channel) -> Bool {
        let id = ObjectIdentifier(channel)
        let accepted = state.withLock { state in
            guard !state.closing, state.channels.count < maxConnections else { return false }
            state.channels[id] = channel
            return true
        }
        guard accepted else { return false }
        channel.closeFuture.whenComplete { _ in
            let waiters = self.state.withLock { state in
                state.channels.removeValue(forKey: id)
                return state.drainedWaiters()
            }
            for waiter in waiters { waiter.resume() }
        }
        return true
    }

    func startRequest(_ operation: @escaping @Sendable () async -> Void) -> Task<Void, Never>? {
        state.withLock { state in
            guard !state.closing else { return nil }
            let id = UUID()
            let task = Task {
                defer { self.finishedRequest(id) }
                await operation()
            }
            state.tasks[id] = task
            return task
        }
    }

    private func finishedRequest(_ id: UUID) {
        let waiters = state.withLock { state in
            state.tasks.removeValue(forKey: id)
            return state.drainedWaiters()
        }
        for waiter in waiters { waiter.resume() }
    }

    func beginShutdown() {
        let (channels, tasks) = state.withLock { state in
            state.closing = true
            return (Array(state.channels.values), Array(state.tasks.values))
        }
        // Cancellation handlers can call back into the tracker; keep them outside the lock.
        for task in tasks { task.cancel() }
        for channel in channels { channel.close(promise: nil) }
    }

    func waitUntilDrained() async {
        await withCheckedContinuation { continuation in
            let waiters = state.withLock { state in
                state.waiters.append(continuation)
                return state.drainedWaiters()
            }
            for waiter in waiters { waiter.resume() }
        }
    }
}

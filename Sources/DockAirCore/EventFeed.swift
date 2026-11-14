/// One `/events` response: the replayed history, then the live stream if the
/// window is still open. History is selected and the subscription made in the
/// same gateway turn, so nothing is lost or repeated between them. Replay is
/// written directly rather than through the live stream, so a full ring cannot
/// overflow that stream's 64-event buffer and disconnect the subscriber.
struct EventFeed: Sendable {
    struct Subscription: Sendable {
        let stream: AsyncStream<JSON>
        let finish: @Sendable () -> Void
    }
    let replay: [JSON]
    let live: Subscription?
    let deadline: Duration?
    let include: @Sendable (JSON) -> Bool

    /// Moby sends no live event after `until`: a timer ends the response.
    func run(_ write: (JSON) async throws -> Void) async throws {
        defer { live?.finish() }
        for event in replay {
            try Task.checkCancellation()
            try await write(event)
        }
        guard let live else { return }
        let timer = deadline.map { delay in
            Task {
                try? await Task.sleep(for: delay)
                live.finish()
            }
        }
        defer { timer?.cancel() }
        for await event in live.stream {
            try Task.checkCancellation()
            guard include(event) else { continue }
            try await write(event)
        }
    }
}

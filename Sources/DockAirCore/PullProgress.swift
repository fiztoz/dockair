import Foundation
import Synchronization
import TerminalProgress

/// Aggregate transfer counters of one image pull.
public struct ImagePullProgress: Sendable, Equatable {
    public var bytes: Int64 = 0
    public var totalBytes: Int64 = 0
    public var blobs: Int = 0
    public var totalBlobs: Int = 0

    public init(bytes: Int64 = 0, totalBytes: Int64 = 0, blobs: Int = 0, totalBlobs: Int = 0) {
        self.bytes = bytes
        self.totalBytes = totalBytes
        self.blobs = blobs
        self.totalBlobs = totalBlobs
    }

    var docker: JSON {
        let phase = bytes > 0 || totalBytes > 0 ? "Downloading" : "Resolving image"
        let status = totalBlobs > 0 ? "\(phase) (\(blobs)/\(totalBlobs) blobs)" : phase
        var message: JSON = ["id": "image", "status": .string(status)]
        if bytes > 0 || totalBytes > 0 {
            message["progressDetail"] = [
                "current": .integer(bytes), "total": .integer(totalBytes),
            ]
        }
        return message
    }
}

/// Nothing arrived for `pullStallLimit`. The text names only the image, so a pull with a login can show it too.
struct PullStalled: Error, CustomStringConvertible {
    let reference: String
    var description: String {
        "received nothing for \(reference) in 5 minutes; the registry transfer stalled. Retry the pull"
    }
}

/// Runs an image pull, passes its progress on, and gives up once nothing has arrived for `stallLimit`.
func withPullProgress<T: Sendable>(
    _ reference: String, stallLimit: Duration = pullStallLimit,
    progress: @escaping @Sendable (ImagePullProgress) async -> Void,
    _ pull: @escaping @Sendable (_ update: @escaping ProgressUpdateHandler) async throws -> T
) async throws -> T {
    let tracker = PullProgressTracker()
    let (updates, continuation) = AsyncStream.makeStream(
        of: ImagePullProgress.self, bufferingPolicy: .bufferingNewest(1))
    // One publisher coalesces frequent callbacks while a slow Docker client catches up. The transfer never
    // waits for that client, so a suspended one does not look like a stall.
    let publisher = Task {
        for await update in updates {
            await progress(update)
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
    let result: T
    do {
        result = try await withProgressDeadline(idle: stallLimit, stalled: PullStalled(reference: reference)) {
            progressed in
            try await pull { events in
                progressed()
                if let update = tracker.update(events) { continuation.yield(update) }
            }
        }
    } catch {
        continuation.finish()
        await publisher.value
        throw error
    }
    continuation.finish()
    await publisher.value
    return result
}

/// Transfer callbacks may run concurrently; only bounded snapshots cross to the HTTP publisher.
final class PullProgressTracker: Sendable {
    private let state = Mutex(ImagePullProgress())

    func update(_ events: [ProgressUpdateEvent]) -> ImagePullProgress? {
        state.withLock { value in
            let before = value
            for event in events {
                switch event {
                case .addSize(let amount): value.bytes = max(0, value.bytes + amount)
                case .setSize(let amount): value.bytes = max(0, amount)
                case .addTotalSize(let amount): value.totalBytes = max(0, value.totalBytes + amount)
                case .setTotalSize(let amount): value.totalBytes = max(0, amount)
                case .addItems(let count): value.blobs = max(0, value.blobs + count)
                case .setItems(let count): value.blobs = max(0, count)
                case .addTotalItems(let count): value.totalBlobs = max(0, value.totalBlobs + count)
                case .setTotalItems(let count): value.totalBlobs = max(0, count)
                default: break
                }
            }
            return value == before ? nil : value
        }
    }
}

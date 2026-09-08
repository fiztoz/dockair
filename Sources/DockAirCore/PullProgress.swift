import Foundation
import Synchronization
import TerminalProgress

/// Aggregate transfer counters reported by Apple's image service.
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

/// Native callbacks may run concurrently; only bounded snapshots cross to the HTTP publisher.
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

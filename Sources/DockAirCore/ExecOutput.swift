import Foundation

/// Keep one frame in flight and acknowledge it only after its socket write.
/// A slow client then pauses the native pipe reader instead of losing bytes.
actor ExecOutput {
    nonisolated let stream: AsyncThrowingStream<ExecFrame, any Error>
    private let continuation: AsyncThrowingStream<ExecFrame, any Error>.Continuation
    private let writes = MutationGate()
    private let discardOnClose: Bool
    private var closed = false
    private var sequence = 0
    private var receipt: (id: Int, continuation: AsyncStream<Void>.Continuation)?

    init(discardOnClose: Bool) {
        (stream, continuation) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingOldest(1))
        self.discardOnClose = discardOnClose
        continuation.onTermination = { [weak self] _ in
            Task { await self?.close() }
        }
    }

    func write(_ channel: UInt8, _ data: Data) async throws {
        await writes.acquire()
        defer { writes.release() }
        if closed {
            if discardOnClose { return }
            throw CancellationError()
        }
        try Task.checkCancellation()
        let (acknowledgements, acknowledgement) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
        sequence += 1
        let id = sequence
        receipt = (id, acknowledgement)
        defer {
            receipt = nil
            acknowledgement.finish()
        }
        guard case .enqueued = continuation.yield(ExecFrame(stream: channel, data: data, delivery: id)) else {
            if discardOnClose { return }
            throw CancellationError()
        }
        let received: Void? = await acknowledgements.first(where: { _ in true })
        try Task.checkCancellation()
        guard received != nil else {
            if closed, discardOnClose { return }
            throw CancellationError()
        }
    }

    func delivered(_ id: Int) {
        guard let receipt, receipt.id == id else { return }
        receipt.continuation.yield(())
        receipt.continuation.finish()
        self.receipt = nil
    }

    /// Also wakes a producer whose frame was never delivered because the
    /// connection closed. Detached terminals keep draining discarded output.
    func close() {
        guard !closed else { return }
        closed = true
        continuation.finish()
        receipt?.continuation.finish()
        receipt = nil
    }
}

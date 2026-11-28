import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import Synchronization

/// Coalesce bursts without losing a file edit when an engine event arrives in the same batch.
final class ComposeWatchChanges: Sendable {
    enum Reason: Hashable, Sendable { case files, membership }
    private let pending = Mutex<Set<Reason>>([])
    private let continuation: AsyncStream<Void>.Continuation
    let stream: AsyncStream<Void>

    init() {
        (stream, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func signal(_ reason: Reason) {
        _ = pending.withLock { $0.insert(reason) }
        continuation.yield(())
    }

    func take() -> Set<Reason> {
        pending.withLock {
            let reasons = $0
            $0.removeAll()
            return reasons
        }
    }
}

func composeWatchMembershipPath(project: String) throws -> String {
    let filters: JSON = [
        "type": ["container"], "event": ["start", "rename", "destroy"],
        "label": [.string("com.dockair.compose.project=" + project)],
    ]
    var url = URLComponents()
    url.queryItems = [.init(name: "filters", value: String(decoding: try filters.data(), as: UTF8.self))]
    return "/events?" + (url.percentEncodedQuery ?? "")
}

private final class MembershipHandler: ChannelInboundHandler, Sendable {
    typealias InboundIn = HTTPClientResponsePart
    let changes: ComposeWatchChanges

    init(_ changes: ComposeWatchChanges) { self.changes = changes }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            guard head.status == .ok else {
                context.close(promise: nil)
                return
            }
            // The gateway has registered the subscriber. Catch any scale operation during reconnect.
            changes.signal(.membership)
        case .body(let bytes):
            if bytes.readableBytes > 0 { changes.signal(.membership) }
        case .end:
            context.close(promise: nil)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }
}

/// The engine filters the stream server-side. An idle Watch doesn't inspect containers or scan host trees.
func observeComposeWatchMembership(socket: String, path: String, changes: ComposeWatchChanges) async {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    while !Task.isCancelled {
        do {
            let channel = try await ClientBootstrap(group: group).connectTimeout(.seconds(3))
                .channelInitializer { channel in
                    channel.pipeline.addHTTPClientHandlers().flatMap {
                        channel.pipeline.addHandler(MembershipHandler(changes))
                    }
                }.connect(unixDomainSocketPath: socket).get()
            try await withTaskCancellationHandler {
                defer { channel.close(promise: nil) }
                try Task.checkCancellation()
                let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: path, headers: ["Host": "localhost"])
                channel.write(HTTPClientRequestPart.head(head), promise: nil)
                try await channel.writeAndFlush(HTTPClientRequestPart.end(nil)).get()
                try await channel.closeFuture.get()
            } onCancel: {
                channel.close(promise: nil)
            }
        } catch {
            // Private gateway restarts terminate subscriptions and can leave the socket briefly absent.
        }
        if !Task.isCancelled { try? await Task.sleep(for: .seconds(1)) }
    }
    try? await group.shutdownGracefully()
}

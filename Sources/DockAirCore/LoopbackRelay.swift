import Darwin
import NIOCore
import NIOPosix

/// Relays TCP connections on 127.0.0.1 to one address. Apple's `SocketForwarder` drops the reply to a
/// client that half-closes, does not report an unreachable target and leaves accepted connections open
/// when its listener closes.
final class LoopbackRelay: Sendable {
    let port: Int
    private let listener: any Channel
    private let group: MultiThreadedEventLoopGroup
    private let connections: HTTPConnections

    private init(
        port: Int, listener: any Channel, group: MultiThreadedEventLoopGroup, connections: HTTPConnections
    ) {
        self.port = port
        self.listener = listener
        self.group = group
        self.connections = connections
    }

    /// Port 0 picks a free port. The refusal grace period is shared by all clients, not renewed per connection.
    static func start(
        port: Int, host: String, targetPort: Int, retryRefusedFor: TimeAmount = .seconds(0),
        unreachable: @escaping @Sendable () -> Void = {}
    ) async throws -> LoopbackRelay {
        try await start(
            port: port, host: host, targetPort: targetPort, retryRefusedFor: retryRefusedFor, authorize: nil,
            unreachable: unreachable)
    }

    static func start(
        port: Int, host: String, targetPort: Int, retryRefusedFor: TimeAmount,
        authorize: (@Sendable () async throws -> Void)?, unreachable: @escaping @Sendable () -> Void
    ) async throws -> LoopbackRelay {
        guard (0...65535).contains(port), (1...65535).contains(targetPort) else { throw invalid("invalid relay port") }
        let target = try SocketAddress(ipAddress: host, port: targetPort)
        // One thread: both ends of a connection share an event loop, so a splice needs no locking.
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let connections = HTTPConnections(maxConnections: 1024)
        do {
            // macOS lets a loopback listener with SO_REUSEADDR shadow another process's wildcard one, such
            // as a cluster's own API port. Without the option, a recently closed forward blocks its port.
            if port != 0, await accepts(port, group: group) { throw inUse(port) }
            let deadline = NIODeadline.now() + retryRefusedFor
            let listener = try await ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .serverChannelOption(ChannelOptions.backlog, value: 128)
                .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                .childChannelInitializer { client in
                    guard connections.register(client) else {
                        return client.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel)
                    }
                    let connected: EventLoopFuture<any Channel>
                    if let authorize {
                        let allowed = client.eventLoop.makePromise(of: Void.self)
                        let task = connections.startRequest {
                            do {
                                try await authorize()
                                try Task.checkCancellation()
                                allowed.succeed(())
                            } catch { allowed.fail(error) }
                        }
                        if task == nil { allowed.fail(ChannelError.ioOnClosedChannel) }
                        // Accepted channels become active only after this initializer completes.
                        connected = allowed.futureResult.flatMap {
                            connect(from: client, to: target, retryUntil: deadline)
                        }
                    } else {
                        connected = connect(from: client, to: target, retryUntil: deadline)
                    }
                    connected.whenFailure { error in
                        if case EventLoopError.cancelled = error { return }
                        unreachable()
                    }
                    // NIO starts reading from the client only after this future succeeds.
                    return connected.flatMapThrowing { server in
                        do {
                            let (near, far) = Splice.pair()
                            try client.pipeline.syncOperations.addHandler(near)
                            try server.pipeline.syncOperations.addHandler(far)
                        } catch {
                            server.close(promise: nil)
                            throw error
                        }
                    }
                }.bind(host: "127.0.0.1", port: port).get()
            guard let bound = listener.localAddress?.port else { throw invalid("missing relay port") }
            return LoopbackRelay(port: bound, listener: listener, group: group, connections: connections)
        } catch {
            try? await group.shutdownGracefully()
            if let error = error as? IOError {
                if error.errnoCode == EADDRINUSE { throw inUse(port) }
                if error.errnoCode == EACCES {
                    throw invalid("macOS reserves loopback port \(port) for root; choose a port from 1024 up")
                }
            }
            throw error
        }
    }

    // Retry only a refused TCP handshake, never an established connection or its payload.
    private static func connect(
        from client: any Channel, to target: SocketAddress, retryUntil deadline: NIODeadline,
        timeout: TimeAmount = .seconds(10)
    ) -> EventLoopFuture<any Channel> {
        let loop = client.eventLoop
        return ClientBootstrap(group: loop)
            .connectTimeout(timeout)
            .channelOption(ChannelOptions.autoRead, value: false)
            .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .connect(to: target)
            .flatMapError { error in
                let delay = TimeAmount.milliseconds(100)
                guard (error as? IOError)?.errnoCode == ECONNREFUSED, NIODeadline.now() + delay <= deadline else {
                    return loop.makeFailedFuture(error)
                }
                let retry = loop.flatScheduleTask(in: delay) { () -> EventLoopFuture<any Channel> in
                    let remaining = deadline - NIODeadline.now()
                    guard remaining.nanoseconds > 0 else { return loop.makeFailedFuture(error) }
                    return connect(from: client, to: target, retryUntil: deadline, timeout: remaining)
                }
                client.closeFuture.whenComplete { _ in retry.cancel() }
                return retry.futureResult
            }
    }

    private static func inUse(_ port: Int) -> APIError { conflict("127.0.0.1:\(port) is already in use") }

    private static func accepts(_ port: Int, group: MultiThreadedEventLoopGroup) async -> Bool {
        let probe = try? await ClientBootstrap(group: group).connectTimeout(.seconds(1))
            .connect(host: "127.0.0.1", port: port).get()
        try? await probe?.close()
        return probe != nil
    }

    /// Returns once the port is free and every relayed connection is closed.
    func stop() async {
        connections.beginShutdown()
        try? await listener.close()
        await connections.waitUntilDrained()
        try? await group.shutdownGracefully()
    }
}

/// One end of a relayed connection. Each end reads only while the other can accept a write.
private final class Splice: ChannelDuplexHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    private var peer: Splice?
    private var context: ChannelHandlerContext?
    private var readHeld = false

    static func pair() -> (Splice, Splice) {
        let (near, far) = (Splice(), Splice())
        near.peer = far
        far.peer = near
        return (near, far)
    }

    func handlerAdded(context: ChannelHandlerContext) { self.context = context }
    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        peer = nil
    }

    /// Only the client end is added before its channel is active; the target may be read from now on.
    func channelActive(context: ChannelHandlerContext) {
        peer?.context?.channel.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        peer?.context?.write(wrapOutboundOut(unwrapInboundIn(data)), promise: nil)
    }
    func channelReadComplete(context: ChannelHandlerContext) { peer?.context?.flush() }

    func read(context: ChannelHandlerContext) {
        if peer?.context?.channel.isWritable == true { context.read() } else { readHeld = true }
    }
    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable, let peer, peer.readHeld {
            peer.readHeld = false
            peer.context?.read()
        }
        context.fireChannelWritabilityChanged()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? ChannelEvent, event == .inputClosed {
            peer?.context?.close(mode: .output, promise: nil)
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }
    /// NIO closes an end fully once both directions are done, which can be long before a slow reader at
    /// the other end has taken everything. Closing that end at once would cut its reply short.
    func channelInactive(context: ChannelHandlerContext) {
        if let other = peer?.context {
            let channel = other.channel
            other.writeAndFlush(wrapOutboundOut(ByteBuffer())).whenComplete { _ in channel.close(promise: nil) }
        }
        context.fireChannelInactive()
    }
    func errorCaught(context: ChannelHandlerContext, error: any Error) { context.close(promise: nil) }
}

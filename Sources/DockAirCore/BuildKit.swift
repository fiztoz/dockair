import Darwin
import Foundation
import NIOCore
import NIOPosix
import Synchronization

/// A private, transparent BuildKit endpoint for Buildx's remote driver. Apple's
/// builder owns the daemon and cache; each connection owns only a dial-stdio exec.
public final class BuildKitServer: Sendable {
    private let group: MultiThreadedEventLoopGroup
    private let channel: any Channel
    private let connections: HTTPConnections
    private let stopTask = Mutex<Task<Void, Never>?>(nil)
    public let socket: String

    private init(
        group: MultiThreadedEventLoopGroup, channel: any Channel, connections: HTTPConnections, socket: String
    ) {
        self.group = group
        self.channel = channel
        self.connections = connections
        self.socket = socket
    }

    /// Requires an already-running native builder (`container builder start`).
    /// This does not create, reconfigure or stop Apple's shared builder.
    public static func start(runtime: any ContainerRuntime, socket: String) async throws -> BuildKitServer {
        try await start(runtime: runtime, socket: socket, worker: "buildkit")
    }

    /// Exposes buildkitd in the selected running native container. The caller owns the worker's lifecycle.
    public static func start(runtime: any ContainerRuntime, socket: String, worker: String) async throws
        -> BuildKitServer
    {
        try await checkBuildKit(runtime, worker: worker)
        try prepareSocket(socket)
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        let connections = HTTPConnections(maxConnections: 32)
        do {
            let channel = try await ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.backlog, value: 32)
                .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                .childChannelOption(ChannelOptions.autoRead, value: false)
                .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 1)
                .childChannelInitializer { channel in
                    guard connections.register(channel) else {
                        return channel.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel)
                    }
                    let connection = DuplexConnection(channel: channel)
                    let handler = BuildKitHandler(
                        connection: connection, runtime: runtime, worker: worker, connections: connections)
                    do {
                        try channel.pipeline.syncOperations.addHandler(handler)
                        return channel.eventLoop.makeSucceededFuture(())
                    } catch { return channel.eventLoop.makeFailedFuture(error) }
                }.bind(unixDomainSocketPath: socket, cleanupExistingSocketFile: false).get()
            guard chmod(socket, 0o600) == 0 else {
                try? await channel.close()
                unlink(socket)
                throw POSIXError(.EACCES)
            }
            return BuildKitServer(group: group, channel: channel, connections: connections, socket: socket)
        } catch {
            connections.beginShutdown()
            await connections.waitUntilDrained()
            try? await group.shutdownGracefully()
            throw error
        }
    }

    public func wait() async throws { try await channel.closeFuture.get() }

    public func stop() async {
        let task = stopTask.withLock { current in
            if let current { return current }
            let task = Task {
                connections.beginShutdown()
                try? await channel.close()
                await connections.waitUntilDrained()
                try? await group.shutdownGracefully()
                unlink(socket)
            }
            current = task
            return task
        }
        await task.value
    }
}

private let buildKitAddress = "unix:///run/buildkit/buildkitd.sock"

func buildKitRequest(_ arguments: [String], interactive: Bool = false) -> JSON {
    [
        "Cmd": .strings(["/usr/bin/buildctl", "--addr", buildKitAddress] + arguments),
        "User": "0:0", "WorkingDir": "/", "Env": ["PATH=/usr/bin:/bin:/usr/local/bin", "LC_ALL=C"],
        "AttachStdout": true, "AttachStderr": true, "OpenStdin": .bool(interactive), "Tty": false,
    ]
}

func checkBuildKit(_ runtime: any ContainerRuntime, worker: String = "buildkit") async throws {
    guard !worker.isEmpty else { throw invalid("BuildKit worker name is empty") }
    let remedy = worker == "buildkit" ? "Run 'container builder start'" : "Start the selected worker and its buildkitd"
    let description = worker == "buildkit" ? "native BuildKit builder" : "native BuildKit worker '\(worker)'"
    let snapshot: JSON
    do { snapshot = try await runtime.container(worker) } catch {
        throw APIError(503, "\(description) is unavailable. \(remedy): \(error)")
    }
    guard snapshot["status"]["state"].string == "running" else {
        throw APIError(503, "\(description) is not running. \(remedy)")
    }
    let code = try await withTimeout(.seconds(30)) {
        try await runtime.execute(
            worker, request: buildKitRequest(["debug", "info"]), stdin: nil,
            started: { _ in }, output: { _, _ in })
    }
    guard code == 0 else {
        throw APIError(503, "native builder's buildctl cannot reach BuildKit (exit \(code))")
    }
}

/// Docker's engine always serves BuildKit, and Buildx quietly falls back to a
/// privileged `docker-container` builder when its `/grpc` probe fails, so the
/// Docker endpoints start Apple's builder on demand, as `container build` does.
/// Concurrent callers share one start.
actor BuildKitStarter {
    private var starting: Task<Void, any Error>?
    /// Why the native builder last failed to start, for the Buildx fallback refusal.
    private(set) var lastFailure: String?

    func ensure(
        _ runtime: any ContainerRuntime, protectDefaultBridge: Bool = false, readiness: Duration = .seconds(60),
        create: @escaping @Sendable () async throws -> Void
    ) async throws {
        if (try? await checkBuildKit(runtime)) != nil {
            lastFailure = nil
            return
        }
        if let starting { return try await starting.value }
        let task = Task {
            try await startBuildKit(
                runtime, protectDefaultBridge: protectDefaultBridge, readiness: readiness, create: create)
        }
        starting = task
        defer { starting = nil }
        do {
            try await task.value
            lastFailure = nil
        } catch {
            lastFailure = runtimeError(error).message
            throw error
        }
    }
}

extension Gateway {
    /// Buildx picks its default driver by dialing `/grpc`. When Apple's builder cannot be
    /// reached it silently creates this privileged `docker-container` builder instead, with
    /// its own cache disk and an `unless-stopped` restart policy. A builder made on purpose
    /// with `docker buildx create` is named `buildx_buildkit_<name>0` and is not affected.
    func buildxFallbackRefusal() async -> APIError {
        let reason = await buildKitStarter.lastFailure.map { " (\($0))" } ?? ""
        return APIError(
            503,
            "Buildx fell back to a docker-container builder because Apple's builder is unavailable\(reason). "
                + "DockAir does not run that fallback: start Apple's builder with 'container builder start' and retry, "
                + "or create one deliberately with 'docker buildx create --driver docker-container'")
    }
}

/// A stopped builder is started as it is. Apple's `builder start` deletes and
/// recreates it, cache included, when its resources, DNS or environment differ
/// from the defaults, so that command only runs when no builder exists.
func startBuildKit(
    _ runtime: any ContainerRuntime, protectDefaultBridge: Bool, readiness: Duration,
    create: @Sendable () async throws -> Void
) async throws {
    var snapshot: JSON?
    do { snapshot = try await runtime.container("buildkit") } catch {
        guard runtimeError(error).status == 404 else { throw error }
    }
    switch snapshot?["status"]["state"].string {
    case nil:
        // Apple's builder create command always attaches the new VM to its built-in bridge.
        if protectDefaultBridge { try await checkDefaultBridgeAvailability(runtime.containers()) }
        try await create()
    case "stopped":
        // Its SSH forwarding needs the agent socket of whoever runs `container builder start`.
        guard snapshot?["configuration"]["ssh"].bool != true else {
            throw APIError(503, "native BuildKit builder forwards an SSH agent; run 'container builder start'")
        }
        let networks = snapshot?["configuration"]["networks"] ?? .null
        if protectDefaultBridge,
            networks == .null || networks.array.contains(where: { $0["network"].string == "default" })
        {
            try await checkDefaultBridgeAvailability(runtime.containers())
        }
        _ = try await runtime.start("buildkit", stdin: nil)
    case "running": break
    case let state?: throw APIError(503, "native BuildKit builder is \(state); try again once it has stopped")
    }
    // buildkitd starts after the VM boots.
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: readiness)
    while true {
        do { return try await checkBuildKit(runtime) } catch {
            guard clock.now < deadline else { throw error }
            try await Task.sleep(for: .milliseconds(500))
        }
    }
}

func bridgeBuildKit(_ runtime: any ContainerRuntime, connection: DuplexConnection, worker: String = "buildkit")
    async throws
{
    let console = try ConsoleSession(openStdin: true)
    let stdin = await console.stdin
    do {
        try await connection.bridge(console: console, detachKeys: [], closeStdin: true, closeOnDisconnect: true) {
            output in
            let code = try await runtime.execute(
                worker, request: buildKitRequest(["dial-stdio"], interactive: true), stdin: stdin,
                started: { await console.connected($0) },
                output: { stream, data in
                    // Only stdout is the BuildKit protocol. Never mix diagnostics
                    // into HTTP/2 frames or retain session/secret payloads on disk.
                    if stream == 1 { try await output.write(data) }
                })
            if code != 0 { throw APIError(502, "BuildKit dial-stdio exited \(code)") }
        }
        await console.finish()
    } catch {
        await console.finish()
        throw error
    }
}

/// Fields are confined to the accepted channel's event loop.
private final class BuildKitHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    let connection: DuplexConnection
    let runtime: any ContainerRuntime
    let worker: String
    let connections: HTTPConnections
    var task: Task<Void, Never>?
    init(connection: DuplexConnection, runtime: any ContainerRuntime, worker: String, connections: HTTPConnections) {
        self.connection = connection
        self.runtime = runtime
        self.worker = worker
        self.connections = connections
    }
    func channelActive(context: ChannelHandlerContext) {
        // With autoRead disabled, a read issued during the initializer can be
        // lost when NIO registers the accepted socket. Start only after activation.
        let channel = context.channel
        let connection = connection
        let runtime = runtime
        let worker = worker
        task = connections.startRequest {
            do {
                try Task.checkCancellation()
                try await bridgeBuildKit(runtime, connection: connection, worker: worker)
            } catch {
                if !Task.isCancelled {
                    FileHandle.standardError.write(Data("DockAir BuildKit connection: \(error)\n".utf8))
                }
            }
            try? await channel.close()
        }
        if task == nil { context.close(promise: nil) }
        context.fireChannelActive()
    }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        while buffer.readableBytes > 0 {
            let bytes = Data(buffer.readBytes(length: min(buffer.readableBytes, 32768))!)
            if case .dropped = connection.continuation.yield(bytes) {
                connection.continuation.finish(throwing: APIError(413, "BuildKit input buffer exceeded"))
                context.close(promise: nil)
                return
            }
        }
    }
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? ChannelEvent, event == .inputClosed { connection.continuation.finish() }
        context.fireUserInboundEventTriggered(event)
    }
    func channelInactive(context: ChannelHandlerContext) {
        connection.continuation.finish()
        task?.cancel()
        context.fireChannelInactive()
    }
    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        connection.continuation.finish(throwing: error)
        task?.cancel()
        context.close(promise: nil)
    }
}

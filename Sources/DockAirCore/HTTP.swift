import Darwin
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import Synchronization

public struct Request: Sendable {
    public let method: String
    public let path: String
    public let query: [String: [String]]
    public let headers: [String: String]
    public let body: Data
    public init(method: String, uri: String, headers: [String: String] = [:], body: Data = Data()) throws {
        guard var components = URLComponents(string: "http://localhost" + uri), components.fragment == nil else {
            throw invalid("invalid request URI")
        }
        // Docker clients form-encode spaces as `+` (Go's url.Values); a literal
        // plus arrives as %2B. URLComponents alone would keep the `+`.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%20")
        self.method = method
        self.path = components.path
        self.headers = headers
        self.body = body
        self.query = Dictionary(grouping: components.queryItems ?? [], by: \.name).mapValues {
            $0.map { $0.value ?? "" }
        }
    }
    func value(_ key: String) -> String { query[key]?.first ?? "" }
    /// Moby's `httputils.BoolValue`: empty, `0`, `no`, `false` and `none` are false after trimming
    /// and case-folding, and every other value is true. docker-py sends `True` and `False`.
    func flag(_ key: String) -> Bool {
        let text = value(key).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["", "0", "no", "false", "none"].contains(text)
    }
    func json() throws -> JSON {
        guard body.count <= 1 << 20 else { throw APIError(413, "JSON request exceeds 1 MiB") }
        do {
            let value = try JSON.decode(body)
            guard case .object = value else { throw invalid("request must be a JSON object") }
            return value
        } catch { throw invalid("invalid JSON request: \(error)") }
    }
    func filters(_ allowed: Set<String>) throws -> [String: [String]] {
        if value("filters").isEmpty { return [:] }
        let json = try JSON.decode(Data(value("filters").utf8))
        guard case .object = json else { throw invalid("filters must be a JSON object") }
        var result: [String: [String]] = [:]
        for (key, value) in json.object {
            guard allowed.contains(key) else { throw unsupported("filter \(key)") }
            switch value {
            case .array(let array):
                for element in array {
                    guard case .string = element else { throw invalid("filter values must be strings") }
                }
                result[key] = array.map(\.string)
            case .object(let object):
                for element in object.values {
                    guard case .bool = element else { throw invalid("filter sets must contain booleans") }
                }
                result[key] = object.filter { $0.value.bool }.map(\.key)
            default: throw invalid("filter values must be arrays or sets")
            }
        }
        return result
    }
}

public struct Response: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data
    var stream: (@Sendable (HTTPOutput) async throws -> Void)?
    var upgrade: (@Sendable (DuplexConnection) async throws -> Void)?
    public init(_ status: Int = 200, json: JSON) throws {
        self.status = status
        headers = ["Content-Type": "application/json"]
        body = try json.data()
        stream = nil
    }
    public init(_ status: Int = 204, body: Data = Data(), headers: [String: String] = [:]) {
        self.status = status
        self.body = body
        self.headers = headers
        self.stream = nil
    }
    init(
        contentType: String, headers: [String: String] = [:],
        stream: @escaping @Sendable (HTTPOutput) async throws -> Void
    ) {
        status = 200
        body = Data()
        self.headers = headers
        self.headers["Content-Type"] = contentType
        self.stream = stream
    }
    init(upgrade: @escaping @Sendable (DuplexConnection) async throws -> Void) {
        status = 101
        headers = ["Content-Type": "application/vnd.docker.raw-stream", "Upgrade": "tcp"]
        body = Data()
        self.upgrade = upgrade
    }
}

/// Writes are awaited, so a slow reader applies backpressure to the producing task.
struct HTTPOutput: Sendable {
    let channel: any Channel
    var raw = false
    func write(_ data: Data) async throws {
        try Task.checkCancellation()
        var buffer = channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        if raw {
            try await channel.writeAndFlush(buffer).get()
        } else {
            try await channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(buffer))).get()
        }
    }
    func json(_ value: JSON) async throws {
        var data = try value.data()
        data.append(10)
        try await write(data)
    }
    func frame(_ stream: UInt8, _ data: Data) async throws {
        for start in stride(from: 0, to: data.count, by: 32768) {
            let chunk = data.subdata(in: start..<min(start + 32768, data.count))
            var framed = Data([stream, 0, 0, 0])
            var size = UInt32(chunk.count).bigEndian
            withUnsafeBytes(of: &size) { framed.append(contentsOf: $0) }
            framed.append(chunk)
            try await write(framed)
        }
    }
}

/// All mutable handler fields are confined to its channel's event loop.
private final class HTTPHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    let gateway: Gateway
    let connections: HTTPConnections
    var head: HTTPRequestHead?
    var body = Data()
    /// `docker load` bodies are written here instead of `body`: images can be gigabytes.
    var spool: (path: String, file: FileHandle)?
    var spooled = 0
    var imageLoad = false
    var build = false
    var bodyLimit = 1 << 20
    var task: Task<Void, Never>?
    var handling = false
    init(gateway: Gateway, connections: HTTPConnections) {
        self.gateway = gateway
        self.connections = connections
    }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            guard !handling, self.head == nil else {
                context.close(promise: nil)
                return
            }
            self.head = head
            let path = head.uri.prefix { $0 != "?" }
            imageLoad = head.method == .POST && path.hasSuffix("/images/load")
            build = head.method == .POST && path.hasSuffix("/build")
            if imageLoad {
                bodyLimit = maxImageArchiveBytes
            } else if build || (head.method == .PUT && path.hasSuffix("/archive")) {
                bodyLimit = maxBuildBytes
            } else if head.method == .POST, path.hasSuffix("/images/create"),
                let request = try? Request(method: "POST", uri: head.uri),
                request.value("fromImage").isEmpty, !request.value("fromSrc").isEmpty
            {
                bodyLimit = maxBuildBytes
            }
            if let length = head.headers.first(name: "Content-Length").flatMap(UInt64.init), length > UInt64(bodyLimit)
            {
                fail(context, APIError(413, "request body exceeds \(bodyLimit) bytes"))
                return
            }
            if head.headers["expect"].contains(where: { $0.lowercased() == "100-continue" }) {
                context.writeAndFlush(wrapOutboundOut(.head(.init(version: .http1_1, status: .continue))), promise: nil)
            }
        case .body(var buffer):
            guard !handling else { return }
            guard (imageLoad ? spooled : body.count) <= bodyLimit - buffer.readableBytes else {
                fail(context, APIError(413, "request body exceeds \(bodyLimit) bytes"))
                return
            }
            if imageLoad {
                do {
                    if spool == nil {
                        let path = gateway.store.directory + "/upload-" + newID()
                        guard
                            FileManager.default.createFile(
                                atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
                        else { throw APIError(500, "cannot stage the uploaded archive") }
                        spool = (path, try FileHandle(forWritingTo: URL(fileURLWithPath: path)))
                    }
                    let count = buffer.readableBytes
                    try buffer.withUnsafeReadableBytes { try spool?.file.write(contentsOf: $0) }
                    buffer.moveReaderIndex(forwardBy: count)
                    spooled += count
                } catch {
                    fail(context, runtimeError(error))
                }
                return
            }
            if let bytes = buffer.readBytes(length: buffer.readableBytes) { body.append(contentsOf: bytes) }
        case .end:
            guard let head, !handling else { return }
            handling = true
            do {
                var headers = Dictionary(
                    head.headers.map { ($0.name.lowercased(), $0.value) },
                    uniquingKeysWith: { _, new in new })
                let sessionMethods = head.headers["x-docker-expose-session-grpc-method"]
                if !sessionMethods.isEmpty {
                    headers["x-docker-expose-session-grpc-method"] = sessionMethods.joined(separator: ",")
                }
                if let spool {
                    // Mapped, then unlinked: the mapping keeps the bytes until the request is done.
                    try spool.file.close()
                    body = try Data(contentsOf: URL(fileURLWithPath: spool.path), options: .alwaysMapped)
                    discardSpool()
                }
                let request = try Request(method: head.method.rawValue, uri: head.uri, headers: headers, body: body)
                body = Data()
                let channel = context.channel
                let gateway = gateway
                task = connections.startRequest {
                    do {
                        try Task.checkCancellation()
                        var response = await gateway.handle(request)
                        try Task.checkCancellation()
                        var headers = HTTPHeaders(response.headers.map { ($0.key, $0.value) })
                        headers.add(name: "API-Version", value: dockerAPIVersion)
                        // Moby's version middleware sends the daemon OS on every response;
                        // the Docker CLI needs it to parse options such as `--device`.
                        headers.add(name: "OSType", value: "linux")
                        headers.add(name: "Builder-Version", value: "1")
                        headers.add(name: "Docker-Experimental", value: "false")
                        headers.add(name: "Server", value: "DockAir/\(dockAirVersion)")
                        headers.replaceOrAdd(name: "Connection", value: response.status == 101 ? "Upgrade" : "close")
                        if response.stream == nil && response.upgrade == nil {
                            headers.add(name: "Content-Length", value: String(response.body.count))
                        } else if response.stream != nil, head.version != .http1_0, request.method != "HEAD" {
                            // Go's server, and so Moby, chunks an HTTP/1.1 response of unknown length.
                            // docker-py reads a stream piece by piece only when it is chunked
                            // (`_stream_helper`); otherwise it waits for the end of the body and
                            // parses all of it as one JSON value. The encoder frames the body from
                            // this header.
                            headers.add(name: "Transfer-Encoding", value: "chunked")
                        }
                        if let upgrade = response.upgrade {
                            // Docker also supports raw streams without an Upgrade
                            // request. Dockerode waits for HTTP 200 in that mode.
                            let status: HTTPResponseStatus
                            if request.headers["upgrade"] != nil {
                                status = .switchingProtocols
                            } else {
                                status = .ok
                                headers.remove(name: "Upgrade")
                                headers.replaceOrAdd(name: "Connection", value: "close")
                            }
                            let connection = DuplexConnection(channel: channel)
                            try await channel.setOption(ChannelOptions.autoRead, value: false).get()
                            try await channel.setOption(ChannelOptions.maxMessagesPerRead, value: 1).get()
                            try await channel.eventLoop.submit {
                                try channel.pipeline.syncOperations.addHandler(
                                    RawHandler(connection: connection, task: self.task))
                            }.get()
                            try await channel.pipeline.removeHandler(self).get()
                            try await channel.pipeline.removeHandler(name: "http-decoder").get()
                            try await channel.writeAndFlush(
                                HTTPServerResponsePart.head(
                                    .init(version: .http1_1, status: status, headers: headers)
                                )
                            ).get()
                            try await channel.pipeline.removeHandler(name: "http-encoder").get()
                            try await upgrade(connection)
                            try? await channel.close()
                            return
                        }
                        try await channel.writeAndFlush(
                            HTTPServerResponsePart.head(
                                .init(version: .http1_1, status: .init(statusCode: response.status), headers: headers))
                        ).get()
                        if request.method != "HEAD" {
                            let output = HTTPOutput(channel: channel)
                            // The stream owns what the request staged, such as an upload's workspace.
                            // Release it before the end of the body, which is where the client of a
                            // chunked response stops waiting.
                            if let stream = response.stream.take() {
                                try await stream(output)
                            } else if !response.body.isEmpty {
                                try await output.write(response.body)
                            }
                        }
                        try Task.checkCancellation()
                        try await channel.writeAndFlush(HTTPServerResponsePart.end(nil)).get()
                    } catch {
                        // Headers may already be sent. Stream handlers report their own errors.
                    }
                    try? await channel.close()
                }
                if task == nil { context.close(promise: nil) }
            } catch { fail(context, runtimeError(error)) }
        }
    }
    func discardSpool() {
        guard let spool else { return }
        try? spool.file.close()
        unlink(spool.path)
        self.spool = nil
    }
    func fail(_ context: ChannelHandlerContext, _ error: APIError) {
        handling = true
        body = Data()
        discardSpool()
        let data = (try? JSON.object(["message": .string(error.message)]).data()) ?? Data()
        var buffer = context.channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        let head = HTTPResponseHead(
            version: .http1_1, status: .init(statusCode: error.status),
            headers: ["Content-Type": "application/json", "Content-Length": String(data.count), "Connection": "close"])
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        let channel = context.channel
        let status = error.status
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { result in
            guard status == 413, case .success = result else {
                channel.close(promise: nil)
                return
            }
            // Like Go's net/http closeWriteAndWait (go1.27.5 server.go:1819–1870, 2171–2173),
            // signal EOF without breaking the client's in-flight write before it reads the 413.
            // "handling" discards further body parts; peer EOF or shutdown can close us sooner.
            channel.close(mode: .output, promise: nil)
            let deadline = channel.eventLoop.scheduleTask(in: .milliseconds(500)) {
                channel.close(promise: nil)
            }
            channel.closeFuture.whenComplete { _ in deadline.cancel() }
        }
    }
    func channelInactive(context: ChannelHandlerContext) {
        task?.cancel()
        discardSpool()
        context.fireChannelInactive()
    }
    /// The client closed its connection, or only its sending side. Go's server ends the request in both cases,
    /// and so Moby stops a classic build (v26.1.0 builder/dockerfile/builder.go:285). A build can pull or run a
    /// step for minutes without writing anything. Other requests learn of it when they write.
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if build, event as? ChannelEvent == .inputClosed { task?.cancel() }
        context.fireUserInboundEventTriggered(event)
    }
    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        task?.cancel()
        context.close(promise: nil)
    }
}

/// Docker clients send every saved login in one header of a classic build, and an Amazon ECR login takes
/// more than 3 KB. Go's server, and so Moby, reads 1 MiB of headers (net/http `DefaultMaxHeaderBytes`).
let maxHeaderBytes = 1 << 20
private let headerLimits: NIOHTTPDecoderLimitConfiguration = {
    var limits = NIOHTTPDecoderLimitConfiguration()
    limits.maxHeaderFieldSize = maxHeaderBytes
    limits.maxHeaderListSize = maxHeaderBytes
    return limits
}()

public final class GatewayServer: Sendable {
    private let group: MultiThreadedEventLoopGroup
    private let channel: any Channel
    private let gateway: Gateway
    private let hostDNS: HostDNSServer?
    private let connections: HTTPConnections
    public let socket: String
    private let stopTask = Mutex<Task<Void, Never>?>(nil)
    private init(
        group: MultiThreadedEventLoopGroup, channel: any Channel, socket: String, gateway: Gateway,
        connections: HTTPConnections, hostDNS: HostDNSServer?
    ) {
        self.group = group
        self.channel = channel
        self.socket = socket
        self.gateway = gateway
        self.connections = connections
        self.hostDNS = hostDNS
    }
    public static func start(gateway: Gateway, socket: String, hostDNSDomain: String? = nil, hostDNSPort: Int = 10553)
        async throws -> GatewayServer
    {
        try prepareSocket(socket)
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        let connections = HTTPConnections()
        var hostDNS: HostDNSServer?
        do {
            if let hostDNSDomain {
                hostDNS = try await HostDNSServer.start(zone: hostDNSDomain, port: hostDNSPort) { service, project in
                    try await gateway.hostDNSAddresses(service: service, project: project)
                }
            }
            await gateway.servingHostDNS(hostDNS)
            await gateway.startReconciliation()
            let channel = try await ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.backlog, value: 128)
                .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                .childChannelInitializer { channel in
                    guard connections.register(channel) else {
                        return channel.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel)
                    }
                    var configuration = HTTPResponseEncoder.Configuration()
                    configuration.automaticallySetFramingHeaders = false
                    do {
                        try channel.pipeline.syncOperations.addHandler(
                            HTTPResponseEncoder(configuration: configuration), name: "http-encoder")
                        try channel.pipeline.syncOperations.addHandler(
                            ByteToMessageHandler(
                                HTTPRequestDecoder(
                                    leftOverBytesStrategy: .forwardBytes, limitConfiguration: headerLimits)),
                            name: "http-decoder")
                        try channel.pipeline.syncOperations.addHandler(
                            HTTPHandler(gateway: gateway, connections: connections))
                        return channel.eventLoop.makeSucceededFuture(())
                    } catch { return channel.eventLoop.makeFailedFuture(error) }
                }.bind(unixDomainSocketPath: socket, cleanupExistingSocketFile: false).get()
            guard chmod(socket, 0o600) == 0 else {
                try? await channel.close()
                throw POSIXError(.EACCES)
            }
            await gateway.serving(socket: socket)
            return GatewayServer(
                group: group, channel: channel, socket: socket, gateway: gateway, connections: connections,
                hostDNS: hostDNS)
        } catch {
            await hostDNS?.stop()
            connections.beginShutdown()
            await gateway.closeStreams()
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
                await hostDNS?.stop()
                await gateway.closeStreams()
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

func prepareSocket(_ path: String) throws {
    guard path.utf8.count <= 103 else { throw invalid("Unix socket path must be at most 103 bytes on macOS") }
    try privateDirectory(URL(fileURLWithPath: path).deletingLastPathComponent().path)
    var info = stat()
    if lstat(path, &info) != 0 {
        if errno == ENOENT { return }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    guard info.st_mode & S_IFMT == S_IFSOCK else { throw conflict("refusing to replace a non-socket path: \(path)") }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    _ = fcntl(fd, F_SETFL, O_NONBLOCK)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
        buffer.copyBytes(from: path.utf8)
        buffer[path.utf8.count] = 0
    }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected != 0 && errno == ECONNREFUSED else {
        throw conflict("a daemon is already listening, or the socket is not safely removable: \(path)")
    }
    guard unlink(path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

public struct HTTPResult: Sendable {
    public let status: Int
    public let body: Data
}
private final class ClientHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    let promise: EventLoopPromise<HTTPResult>
    var status = 0, body = Data(), complete = false
    init(promise: EventLoopPromise<HTTPResult>) { self.promise = promise }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head): status = Int(head.status.code)
        case .body(var buffer):
            guard body.count + buffer.readableBytes <= 4 << 20 else {
                promise.fail(APIError(502, "daemon response too large"))
                complete = true
                context.close(promise: nil)
                return
            }
            body.append(contentsOf: buffer.readBytes(length: buffer.readableBytes) ?? [])
        case .end:
            if !complete {
                complete = true
                promise.succeed(HTTPResult(status: status, body: body))
            }
        }
    }
    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        if !complete {
            complete = true
            promise.fail(error)
        }
        context.close(promise: nil)
    }
    func channelInactive(context: ChannelHandlerContext) {
        if !complete {
            complete = true
            promise.fail(APIError(502, "daemon connection closed"))
        }
    }
}
/// Only an absent or refused socket permits start to launch a new gateway.
/// A listener that failed to reply may still be serving other clients.
public func existingGatewayStatus(socket: String) async throws -> HTTPResult? {
    do {
        return try await requestDaemon(socket: socket)
    } catch let error as IOError where error.errnoCode == ENOENT || error.errnoCode == ECONNREFUSED {
        return nil
    } catch {
        throw APIError(502, "could not verify gateway status: \(error)")
    }
}

public func requestDaemon(
    socket: String, method: String = "GET", path: String = "/dockair/status", json: JSON? = nil,
    timeoutSeconds: Int64 = 15, deadline: NIODeadline = .distantFuture
) async throws -> HTTPResult {
    let content = try json?.data()
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let loop = group.next()
    let promise = loop.makePromise(of: HTTPResult.self)
    do {
        let connectTimeout = min(TimeAmount.seconds(3), deadline - .now())
        let channel = try await ClientBootstrap(group: group).connectTimeout(connectTimeout)
            .channelInitializer { channel in
                channel.pipeline.addHTTPClientHandlers().flatMap {
                    channel.pipeline.addHandler(ClientHandler(promise: promise))
                }
            }.connect(unixDomainSocketPath: socket).get()
        let closeTask = loop.scheduleTask(deadline: min(deadline, .now() + .seconds(timeoutSeconds))) {
            channel.close(promise: nil)
        }
        var headers: HTTPHeaders = [
            "Host": "localhost", "Connection": "close", "Content-Length": String(content?.count ?? 0),
        ]
        if content != nil { headers.add(name: "Content-Type", value: "application/json") }
        let head = HTTPRequestHead(
            version: .http1_1, method: .RAW(value: method), uri: path,
            headers: headers)
        channel.write(HTTPClientRequestPart.head(head), promise: nil)
        if let content {
            channel.write(HTTPClientRequestPart.body(.byteBuffer(ByteBuffer(bytes: content))), promise: nil)
        }
        try await channel.writeAndFlush(HTTPClientRequestPart.end(nil)).get()
        let result = try await promise.futureResult.get()
        closeTask.cancel()
        try? await channel.close()
        try await group.shutdownGracefully()
        return result
    } catch {
        promise.fail(error)
        try? await group.shutdownGracefully()
        throw error
    }
}

func matches(_ values: [String]?, _ predicate: (String) -> Bool) -> Bool {
    values?.isEmpty != false || values!.contains(where: predicate)
}
func matchesLabels(_ labels: JSON, _ filters: [String]?) -> Bool {
    (filters ?? []).allSatisfy { filter in
        let parts = filter.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        return parts.count == 1
            ? labels.object[parts[0]] != nil : labels[parts[0]].string == parts[1] && labels.object[parts[0]] != nil
    }
}

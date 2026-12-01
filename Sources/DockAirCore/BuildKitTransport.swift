import Darwin
import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import NIOPosix
import Synchronization

typealias BuildKitRPC = NIOAsyncChannel<HTTP2Frame.FramePayload, HTTP2Frame.FramePayload>
typealias BuildKitWriter = NIOAsyncChannelOutboundWriter<HTTP2Frame.FramePayload>

/// HTTP/2 settings for DockAir's BuildKit links, which join local processes only: the Docker
/// client, Apple's builder over vsock and DockAir itself. gRPC sends a bandwidth-delay PING, and
/// SETTINGS window updates, as data arrives; on a local link that is many per millisecond while
/// a large base image or build context streams. NIO's web default of 200 control frames per 30
/// seconds, and the 16384 DockAir used before, end the whole connection with GOAWAY. When that
/// connection is a build session, BuildKit cannot redial it and the build fails with
/// `only one connection allowed`. The limiter stays as a guard against a runaway peer: it
/// pre-allocates one timestamp per permitted frame, so it counts per millisecond.
func buildKitLinkConfiguration() -> NIOHTTP2Handler.ConnectionConfiguration {
    var configuration = NIOHTTP2Handler.ConnectionConfiguration()
    configuration.controlFrameRateLimit.maximumCount = 8192
    configuration.controlFrameRateLimit.windowLength = .milliseconds(1)
    return configuration
}

/// HTTP/2 stream settings for DockAir's local BuildKit links. While exporting an image backed by
/// local `oci-layout://` layers, BuildKit fetches layers in parallel over `Content/Read` streams
/// and cancels reads with `RST_STREAM(CANCEL)` as buffers fill. That routinely exceeds NIO's web
/// default of 200 reset frames per 30 seconds, ending the session with GOAWAY (`the connection is
/// draining` or `only one connection allowed`). Like `buildKitLinkConfiguration()`, the limiter
/// stays as a runaway-peer guard and counts per millisecond to bound its timestamp pre-allocation.
func buildKitStreamConfiguration() -> NIOHTTP2Handler.StreamConfiguration {
    var configuration = NIOHTTP2Handler.StreamConfiguration()
    configuration.streamResetFrameRateLimit.maximumCount = 8192
    configuration.streamResetFrameRateLimit.windowLength = .milliseconds(1)
    return configuration
}

final class BuildKitCapacity: Sendable {
    private let active = Mutex<Set<String>>([])
    func acquire(session: String? = nil) throws -> BuildKitLease {
        let key = session.map { "session:" + $0 } ?? "control:" + newID()
        try active.withLock { active in
            guard !active.contains(key) else { throw conflict("BuildKit session is already connected") }
            guard active.count < 32 else { throw APIError(503, "too many BuildKit connections") }
            active.insert(key)
        }
        return BuildKitLease { self.active.withLock { _ = $0.remove(key) } }
    }
}

final class BuildKitLease: Sendable {
    private let release: @Sendable () -> Void
    init(release: @escaping @Sendable () -> Void) { self.release = release }
    deinit { release() }
}

/// An in-process socket pair lets NIO own HTTP/2 framing and flow control while
/// the native exec and Docker hijack retain their existing bounded byte streams.
struct BuildKitLink: Sendable {
    let raw: DuplexConnection
    let channel: any Channel
    let multiplexer: NIOHTTP2Handler.StreamMultiplexer

    static func make(
        on loop: any EventLoop, mode: NIOHTTP2Handler.ParserMode,
        streams: HTTPConnections,
        receive: @escaping @Sendable (BuildKitRPC) async throws -> Void = { _ in }
    ) async throws -> Self {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw POSIXError(.EIO) }
        for fd in descriptors {
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
                Darwin.close(descriptors[0])
                Darwin.close(descriptors[1])
                throw POSIXError(.EIO)
            }
        }
        let raw = Mutex<DuplexConnection?>(nil)
        let mux = Mutex<NIOHTTP2Handler.StreamMultiplexer?>(nil)
        let rawChannel: any Channel
        do {
            rawChannel = try await ClientBootstrap(group: loop)
                .channelOption(ChannelOptions.autoRead, value: false)
                .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                .channelOption(ChannelOptions.maxMessagesPerRead, value: 1)
                .channelInitializer { channel in
                    let connection = DuplexConnection(channel: channel)
                    raw.withLock { $0 = connection }
                    return channel.pipeline.addHandler(RawHandler(connection: connection, task: nil))
                }.withConnectedSocket(descriptors[0]).get()
        } catch {
            Darwin.close(descriptors[1])
            throw error
        }
        do {
            let channel = try await ClientBootstrap(group: loop)
                .channelInitializer { channel in
                    return channel.configureHTTP2Pipeline(
                        mode: mode, connectionConfiguration: buildKitLinkConfiguration(),
                        streamConfiguration: buildKitStreamConfiguration()
                    ) { stream in
                        guard streams.register(stream) else {
                            return stream.eventLoop.makeFailedFuture(APIError(503, "too many BuildKit streams"))
                        }
                        do {
                            let rpc = try BuildKitRPC(wrappingChannelSynchronously: stream)
                            let task = streams.startRequest {
                                do { try await receive(rpc) } catch { try? await stream.close() }
                            }
                            stream.closeFuture.whenComplete { _ in task?.cancel() }
                            return stream.eventLoop.makeSucceededFuture(())
                        } catch { return stream.eventLoop.makeFailedFuture(error) }
                    }.map { multiplexer in
                        mux.withLock { $0 = multiplexer }
                    }
                }.withConnectedSocket(descriptors[1]).get()
            return Self(raw: raw.withLock { $0! }, channel: channel, multiplexer: mux.withLock { $0! })
        } catch {
            try? await rawChannel.close()
            throw error
        }
    }

    func open() async throws -> BuildKitRPC {
        let promise = channel.eventLoop.makePromise(of: (any Channel).self)
        let result = Mutex<BuildKitRPC?>(nil)
        multiplexer.createStreamChannel(promise: promise) { channel in
            do {
                let rpc = try BuildKitRPC(wrappingChannelSynchronously: channel)
                result.withLock { $0 = rpc }
                return channel.eventLoop.makeSucceededFuture(())
            } catch { return channel.eventLoop.makeFailedFuture(error) }
        }
        _ = try await promise.futureResult.get()
        return result.withLock { $0! }
    }

    func close() async {
        try? await channel.close()
        try? await raw.output.channel.close()
    }
}

func buildKitData(_ data: Data, end: Bool = false) -> HTTP2Frame.FramePayload {
    var buffer = ByteBufferAllocator().buffer(capacity: data.count)
    buffer.writeBytes(data)
    return .data(.init(data: .byteBuffer(buffer), endStream: end))
}

func buildKitPayload(_ frame: HTTP2Frame.FramePayload) throws -> Data? {
    guard case .data(let content) = frame else { return nil }
    guard case .byteBuffer(let buffer) = content.data else { throw invalid("unexpected BuildKit file region") }
    return Data(buffer.readableBytesView)
}

func buildKitEnd(_ frame: HTTP2Frame.FramePayload) -> Bool {
    switch frame {
    case .data(let data): return data.endStream
    case .headers(let headers): return headers.endStream
    default: return false
    }
}

func buildKitHeaders(_ path: String, metadata: [(String, String)] = []) -> HTTP2Frame.FramePayload {
    .headers(
        .init(
            headers: HPACKHeaders(
                [
                    (":method", "POST"), (":scheme", "http"), (":authority", "localhost"), (":path", path),
                    ("content-type", "application/grpc"), ("te", "trailers"),
                ] + metadata)))
}

func buildKitStatus(_ writer: BuildKitWriter, error: (any Error)? = nil) async throws {
    let message = error.map { String(describing: $0) } ?? ""
    let escaped = message.utf8.map { byte in
        byte >= 32 && byte < 127 && byte != 37 ? String(UnicodeScalar(byte)) : String(format: "%%%02X", byte)
    }.joined()
    let status: String
    if let error = error as? APIError {
        status = [400: "3", 404: "5", 409: "9", 413: "8", 501: "12", 503: "14"][error.status] ?? "13"
    } else {
        status = error == nil ? "0" : (error is CancellationError ? "1" : "13")
    }
    try await writer.write(
        .headers(
            .init(
                headers: HPACKHeaders([
                    ("grpc-status", status), ("grpc-message", escaped),
                ]), endStream: true)))
}

func relayBuildKitBytes(_ first: DuplexConnection, _ second: DuplexConnection) async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
        for (source, destination) in [(first, second), (second, first)] {
            group.addTask {
                var iterator = source.input.makeAsyncIterator()
                while true {
                    try Task.checkCancellation()
                    source.output.channel.read()
                    guard let bytes = try await iterator.next() else { return }
                    try await destination.output.write(bytes)
                }
            }
        }
        defer { group.cancelAll() }
        _ = try await group.next()
    }
}

/// The first terminating transport closes all peers. Cleanup is awaited even
/// when a native XPC exec ignores cancellation while it is starting.
func runBuildKitLinks(
    _ links: [BuildKitLink], streams: HTTPConnections,
    operations: [@Sendable () async throws -> Void]
) async throws {
    try await withTaskCancellationHandler {
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for operation in operations { group.addTask { try await operation() } }
                do {
                    _ = try await group.next()
                } catch {
                    streams.beginShutdown()
                    for link in links { await link.close() }
                    group.cancelAll()
                    throw error
                }
                streams.beginShutdown()
                for link in links { await link.close() }
                group.cancelAll()
            }
        } catch {
            await streams.waitUntilDrained()
            throw error
        }
        await streams.waitUntilDrained()
    } onCancel: {
        streams.beginShutdown()
        for link in links {
            link.channel.close(promise: nil)
            link.raw.output.channel.close(promise: nil)
        }
    }
}

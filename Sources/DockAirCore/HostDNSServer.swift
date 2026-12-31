import Darwin
import Foundation
import NIOCore
import NIOPosix
import Synchronization

/// An authoritative, loopback-only split DNS listener. An empty project selects a standalone container name.
public final class HostDNSServer: Sendable {
    public typealias Lookup = @Sendable (_ service: String, _ project: String) async throws -> [String]
    public let port: Int
    public let zone: String
    private let tcp: any Channel
    private let udp: any Channel
    private let group: MultiThreadedEventLoopGroup
    private let requests: HostDNSRequests
    private let stopping = Mutex<Task<Void, Never>?>(nil)

    private init(
        zone: String, port: Int, tcp: any Channel, udp: any Channel, group: MultiThreadedEventLoopGroup,
        requests: HostDNSRequests
    ) {
        self.zone = zone
        self.port = port
        self.tcp = tcp
        self.udp = udp
        self.group = group
        self.requests = requests
    }

    public static func start(zone: String, port: Int, lookup: @escaping Lookup) async throws -> HostDNSServer {
        try await start(zone: zone, port: port, lookup: lookup, beforeUDPBind: nil)
    }

    static func start(
        zone: String, port: Int, lookup: @escaping Lookup,
        beforeUDPBind: (@Sendable (any Channel, Int) async throws -> Void)?
    ) async throws -> HostDNSServer {
        let zone = try hostDNSZone(zone)
        guard (0...65535).contains(port) else { throw invalid("invalid host DNS port") }
        try Task.checkCancellation()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let requests = HostDNSRequests(zone: zone, lookup: lookup)
        var tcp: (any Channel)?
        var udp: (any Channel)?
        do {
            let listener = try await ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .serverChannelOption(ChannelOptions.backlog, value: 32)
                .childChannelInitializer { channel in
                    guard requests.connections.register(channel) else {
                        return channel.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel)
                    }
                    do {
                        try channel.pipeline.syncOperations.addHandler(IdleStateHandler(readTimeout: .seconds(30)))
                        try channel.pipeline.syncOperations.addHandler(ByteToMessageHandler(HostDNSFrames()))
                        try channel.pipeline.syncOperations.addHandler(HostDNSTCP(requests))
                        return channel.eventLoop.makeSucceededVoidFuture()
                    } catch { return channel.eventLoop.makeFailedFuture(error) }
                }.bind(host: "127.0.0.1", port: port).get()
            tcp = listener
            guard let sharedPort = listener.localAddress?.port else { throw invalid("missing host DNS listener port") }
            try await beforeUDPBind?(listener, sharedPort)
            let datagrams = try await DatagramBootstrap(group: group)
                .channelOption(
                    ChannelOptions.recvAllocator,
                    value: FixedSizeRecvByteBufferAllocator(capacity: HostDNSMessage.queryLimit + 1)
                )
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(HostDNSUDP(requests))
                    }
                }.bind(host: "127.0.0.1", port: sharedPort).get()
            udp = datagrams
            try Task.checkCancellation()
            let server = HostDNSServer(
                zone: zone, port: sharedPort, tcp: listener, udp: datagrams, group: group, requests: requests)
            for channel in [listener, datagrams] {
                channel.closeFuture.whenComplete { [weak server] _ in
                    if let server { Task { await server.stop() } }
                }
            }
            return server
        } catch {
            requests.connections.beginShutdown()
            try? await tcp?.close()
            try? await udp?.close()
            await requests.connections.waitUntilDrained()
            try? await group.shutdownGracefully()
            throw error
        }
    }

    public func wait() async throws {
        await withTaskCancellationHandler {
            _ = try? await tcp.closeFuture.get()
        } onCancel: {
            Task { await self.stop() }
        }
        await stop()
        try Task.checkCancellation()
    }

    public func stop() async {
        let task = stopping.withLock { current in
            if let current { return current }
            let task = Task {
                requests.connections.beginShutdown()
                try? await tcp.close()
                try? await udp.close()
                await requests.connections.waitUntilDrained()
                try? await group.shutdownGracefully()
            }
            current = task
            return task
        }
        await task.value
    }
}

private final class HostDNSRequests: Sendable {
    let connections = HTTPConnections(maxConnections: 32)
    let message: HostDNSMessage
    private let outstanding = Mutex(0)

    init(zone: String, lookup: @escaping HostDNSServer.Lookup) {
        message = HostDNSMessage(zone: zone, lookup: lookup)
    }

    func handle(_ bytes: ByteBuffer, udp: Bool, reply: @escaping @Sendable ([UInt8]) async throws -> Void) {
        guard bytes.readableBytes <= HostDNSMessage.queryLimit else { return }
        let accepted = outstanding.withLock { count in
            guard count < 64 else { return false }
            count += 1
            return true
        }
        guard accepted else { return }
        let task = connections.startRequest {
            defer { self.outstanding.withLock { $0 -= 1 } }
            guard let response = await self.message.response(Array(bytes.readableBytesView), udp: udp),
                !Task.isCancelled
            else { return }
            try? await reply(response)
        }
        if task == nil { outstanding.withLock { $0 -= 1 } }
    }
}

private final class HostDNSUDP: ChannelInboundHandler {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    private let requests: HostDNSRequests
    init(_ requests: HostDNSRequests) { self.requests = requests }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let packet = unwrapInboundIn(data)
        let channel = context.channel
        let peer = packet.remoteAddress
        requests.handle(packet.data, udp: true) { bytes in
            try await channel.writeAndFlush(AddressedEnvelope(remoteAddress: peer, data: ByteBuffer(bytes: bytes)))
        }
    }
}

private struct HostDNSFrames: ByteToMessageDecoder {
    typealias InboundOut = ByteBuffer
    mutating func decode(context: ChannelHandlerContext, buffer: inout ByteBuffer) throws -> DecodingState {
        guard let length: UInt16 = buffer.getInteger(at: buffer.readerIndex) else { return .needMoreData }
        guard (12...HostDNSMessage.queryLimit).contains(Int(length)) else { throw invalid("invalid DNS frame length") }
        guard buffer.readableBytes >= 2 + Int(length) else { return .needMoreData }
        buffer.moveReaderIndex(forwardBy: 2)
        if let message = buffer.readSlice(length: Int(length)) { context.fireChannelRead(wrapInboundOut(message)) }
        return .continue
    }
}

private final class HostDNSTCP: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private let requests: HostDNSRequests
    init(_ requests: HostDNSRequests) { self.requests = requests }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let channel = context.channel
        requests.handle(unwrapInboundIn(data), udp: false) { bytes in
            var framed = channel.allocator.buffer(capacity: bytes.count + 2)
            framed.writeInteger(UInt16(bytes.count))
            framed.writeBytes(bytes)
            try await channel.writeAndFlush(framed)
        }
    }
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is IdleStateHandler.IdleStateEvent {
            context.close(promise: nil)
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }
    func errorCaught(context: ChannelHandlerContext, error: any Error) { context.close(promise: nil) }
}

private struct DNSFormatError: Error {}

private struct DNSReader {
    let bytes: [UInt8]
    var offset = 12
    private var nameOffsets = Set<Int>()

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    mutating func number() throws -> Int {
        guard offset + 2 <= bytes.count else { throw DNSFormatError() }
        defer { offset += 2 }
        return Int(bytes[offset]) * 256 + Int(bytes[offset + 1])
    }

    mutating func name() throws -> [[UInt8]] {
        var labels: [[UInt8]] = []
        var cursor = offset
        var wireLength = 1
        var end: Int?
        var pointers = Set<Int>()
        while cursor < bytes.count {
            let length = Int(bytes[cursor])
            if length & 0xc0 == 0xc0 {
                guard cursor + 1 < bytes.count else { throw DNSFormatError() }
                let target = (length & 0x3f) * 256 + Int(bytes[cursor + 1])
                guard target < cursor, nameOffsets.contains(target), pointers.insert(cursor).inserted,
                    pointers.count <= 16
                else { throw DNSFormatError() }
                nameOffsets.insert(cursor)
                if end == nil { end = cursor + 2 }
                cursor = target
                continue
            }
            guard length <= 63, cursor + 1 + length <= bytes.count else { throw DNSFormatError() }
            nameOffsets.insert(cursor)
            cursor += 1
            if length == 0 {
                offset = end ?? cursor
                return labels
            }
            wireLength += 1 + length
            guard wireLength <= 255 else { throw DNSFormatError() }
            labels.append(Array(bytes[cursor..<(cursor + length)]))
            cursor += length
        }
        throw DNSFormatError()
    }
}

struct HostDNSMessage: Sendable {
    // Queries contain one question and at most one EDNS OPT record. Limit incoming allocation,
    // use the classic 512-byte UDP boundary unless negotiated, and cap EDNS replies at 1232.
    static let queryLimit = 4096
    let zone: [String]
    let lookup: HostDNSServer.Lookup

    init(zone: String, lookup: @escaping HostDNSServer.Lookup) {
        self.zone = zone.split(separator: ".").map(String.init)
        self.lookup = lookup
    }

    func response(_ input: [UInt8], udp: Bool) async -> [UInt8]? {
        guard (12...Self.queryLimit).contains(input.count), input[2] & 0x80 == 0 else { return nil }
        let header: [UInt8] = [input[0], input[1], 0x80 | (input[2] & 0x79), 0, 0, 0, 0, 0, 0, 0, 0, 0]
        func errorResponse(_ code: UInt8) -> [UInt8] {
            var result = header
            result[3] = code
            return result
        }
        if input[2] & 0x78 != 0 { return errorResponse(4) }  // NOTIMP for non-standard query operations.
        guard input[4...9].elementsEqual([0, 1, 0, 0, 0, 0]), input[10] == 0, input[11] <= 1 else {
            return errorResponse(1)
        }
        var reader = DNSReader(input)
        do {
            let labels = try reader.name()
            let type = try reader.number()
            let queryClass = try reader.number()
            var advertised: Int?
            var badVersion = false
            if input[11] == 1 {
                guard try reader.name().isEmpty, try reader.number() == 41 else { return errorResponse(1) }
                advertised = min(1232, max(512, try reader.number()))
                badVersion = try reader.number() & 0xff != 0
                _ = try reader.number()  // EDNS flags, including the optional DNSSEC OK bit.
                let length = try reader.number()
                guard reader.offset + length == input.count else { return errorResponse(1) }
                while reader.offset < input.count {
                    _ = try reader.number()
                    let size = try reader.number()
                    guard size <= input.count - reader.offset else { return errorResponse(1) }
                    reader.offset += size
                }
            }
            guard reader.offset == input.count else { return errorResponse(1) }
            var result = header
            result[5] = 1
            for label in labels {
                result.append(UInt8(label.count))
                result += label
            }
            result.append(0)
            result += Self.word(type) + Self.word(queryClass)

            let names = labels.map { label -> String? in
                guard !label.contains(46), let text = String(bytes: label, encoding: .ascii) else { return nil }
                return discoveryName(text)
            }
            let within = names.count >= zone.count && zip(names.suffix(zone.count), zone).allSatisfy { $0.0 == $0.1 }
            let budget = udp ? (advertised ?? 512) : 65535
            let optSize = advertised == nil ? 0 : 11
            var code: UInt8 = 0
            if badVersion {
                // BADVERS (extended rcode 16) is encoded in the OPT TTL field below.
            } else if !within || queryClass != 1 {
                code = 5
            } else {
                result[2] |= 0x04  // Authoritative for the configured zone.
                let prefix = names.dropLast(zone.count)
                if prefix.isEmpty {
                    // The authoritative zone apex exists but has no address records.
                } else if prefix.contains(nil) {
                    code = 3
                } else {
                    let parts = prefix.compactMap { $0 }
                    let project = parts.count > 1 ? parts[parts.count - 1] : ""
                    let service = parts.count > 1 ? parts.dropLast().joined(separator: ".") : parts[0]
                    do {
                        let addresses = try await lookup(service, project)
                        if addresses.isEmpty {
                            code = 3
                        } else {
                            var seen = Set<[UInt8]>()
                            var records: [UInt8] = []
                            for address in addresses {
                                var ip = in_addr()
                                guard !address.contains("\0"), inet_pton(AF_INET, address, &ip) == 1 else {
                                    throw DNSFormatError()
                                }
                                guard type == 1 else { continue }
                                let bytes = withUnsafeBytes(of: &ip) { Array($0) }
                                guard seen.insert(bytes).inserted else { continue }
                                if result.count + records.count + 16 + optSize > budget {
                                    result[2] |= 0x02
                                    break
                                }
                                records += [0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 0, 0, 4] + bytes
                            }
                            let count = Self.word(records.count / 16)
                            result[6] = count[0]
                            result[7] = count[1]
                            result += records
                        }
                    } catch {
                        result[2] &= ~0x04
                        code = 2
                    }
                }
            }
            result[3] = code
            if advertised != nil {
                result[11] = 1
                result += [0, 0, 41, 4, 208, badVersion ? 1 : 0, 0, 0, 0, 0, 0]
            }
            return result
        } catch { return errorResponse(1) }
    }

    static func word(_ value: Int) -> [UInt8] { [UInt8(value >> 8), UInt8(value & 255)] }
}

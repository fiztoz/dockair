import Foundation
import NIOCore
import NIOEmbedded
import NIOHTTP2
import Testing

@testable import DockAirCore

/// A burst of PINGs, as gRPC's bandwidth-delay probes send while a large layer or build context
/// streams over a local link. NIO's limit used to end the build session with GOAWAY.
private func pingBurst(_ configuration: NIOHTTP2Handler.ConnectionConfiguration, count: Int) throws -> (any Error)? {
    let channel = EmbeddedChannel()
    defer { _ = try? channel.finish() }
    try channel.pipeline.syncOperations.addHandler(
        NIOHTTP2Handler(mode: .server, connectionConfiguration: configuration, streamConfiguration: .init()))
    try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
    var buffer = channel.allocator.buffer(capacity: 24 + 9 + count * 17)
    buffer.writeString("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
    buffer.writeBytes([0, 0, 0, 4, 0, 0, 0, 0, 0])  // empty SETTINGS
    for index in 0..<count {
        buffer.writeBytes([0, 0, 8, 6, 0, 0, 0, 0, 0])  // PING, 8 opaque bytes
        buffer.writeInteger(UInt64(index))
    }
    do {
        try channel.writeInbound(buffer)
        try channel.throwIfErrorCaught()
        return nil
    } catch {
        return error
    }
}

@Test func buildKitLinksTolerateLocalPingBursts() throws {
    let current = try pingBurst(buildKitLinkConfiguration(), count: 20_000)
    #expect(current == nil, "\(String(reflecting: current))")
    // The previous limit, 16384 control frames per 30 seconds, closed the connection.
    var previous = NIOHTTP2Handler.ConnectionConfiguration()
    previous.controlFrameRateLimit.maximumCount = 16384
    let error = try pingBurst(previous, count: 20_000)
    #expect(
        error.map { String(describing: $0).contains("ExcessiveControlFrames") } == true, "\(String(describing: error))")
}

private func outboundContainsGoAway(_ channel: EmbeddedChannel) throws -> Bool {
    var outbound = channel.allocator.buffer(capacity: 0)
    while var chunk = try channel.readOutbound(as: ByteBuffer.self) {
        outbound.writeBuffer(&chunk)
    }
    while outbound.readableBytes >= 9 {
        guard let header = outbound.readBytes(length: 9) else { break }
        if header[3] == 0x07 { return true }
        let length = (Int(header[0]) << 16) | (Int(header[1]) << 8) | Int(header[2])
        guard outbound.readableBytes >= length else { break }
        outbound.moveReaderIndex(forwardBy: length)
    }
    return false
}

/// A burst of client HEADERS + RST_STREAM(CANCEL) cycles, as BuildKit's parallel Content/Read
/// streams emit while fetching local base image layers. NIO's default limit (200 per 30 seconds)
/// used to end the build session with GOAWAY.
private func resetBurst(
    _ configuration: NIOHTTP2Handler.StreamConfiguration, count: Int
) throws -> (error: (any Error)?, sentGoAway: Bool) {
    let channel = EmbeddedChannel()
    defer { _ = try? channel.finish() }
    try channel.pipeline.syncOperations.addHandler(
        NIOHTTP2Handler(
            mode: .server, connectionConfiguration: buildKitLinkConfiguration(),
            streamConfiguration: configuration))
    try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
    // HPACK static-table request block: :method POST (0x83), :scheme http (0x86), :path / (0x84).
    let headerBlock: [UInt8] = [0x83, 0x86, 0x84]
    var buffer = channel.allocator.buffer(capacity: 24 + 9 + count * (9 + headerBlock.count + 13))
    buffer.writeString("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
    buffer.writeBytes([0, 0, 0, 4, 0, 0, 0, 0, 0])  // empty SETTINGS
    for index in 0..<count {
        let streamID = UInt32(index * 2 + 1)
        buffer.writeBytes([0, 0, UInt8(headerBlock.count), 1, 0x04])  // HEADERS, END_HEADERS
        buffer.writeInteger(streamID)
        buffer.writeBytes(headerBlock)
        buffer.writeBytes([0, 0, 4, 3, 0])  // RST_STREAM, 4-byte error code
        buffer.writeInteger(streamID)
        buffer.writeInteger(UInt32(0x08))  // CANCEL
    }
    var caught: (any Error)?
    do {
        try channel.writeInbound(buffer)
        try channel.throwIfErrorCaught()
    } catch {
        caught = error
    }
    return (caught, try outboundContainsGoAway(channel))
}

@Test func buildKitLinksTolerateLocalResetBursts() throws {
    let configuration = buildKitStreamConfiguration()
    #expect(configuration.streamResetFrameRateLimit.maximumCount == 8192)
    #expect(configuration.streamResetFrameRateLimit.windowLength == .milliseconds(1))
    let current = try resetBurst(configuration, count: 1_000)
    #expect(current.error == nil, "\(String(reflecting: current.error))")
    #expect(!current.sentGoAway)
    // NIOHTTP2's web default, 200 stream resets per 30 seconds, closed the connection with GOAWAY.
    let previous = try resetBurst(NIOHTTP2Handler.StreamConfiguration(), count: 1_000)
    #expect(
        previous.error.map { String(describing: $0).contains("ExcessiveRSTFrames") } == true,
        "\(String(describing: previous.error))")
    #expect(previous.sentGoAway)
}

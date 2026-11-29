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

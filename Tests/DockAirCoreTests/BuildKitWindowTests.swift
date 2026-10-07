import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import NIOPosix
import Testing

@testable import DockAirCore

@Test func buildKitProxyDrainsConcurrentRPCs() async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let streams = HTTPConnections(maxConnections: 128)
    let payload = Data((0..<1_700_000).map { UInt8($0 % 251) })
    let native = try await BuildKitLink.make(on: group.next(), mode: .client, streams: streams)
    let daemon = try await BuildKitLink.make(on: group.next(), mode: .server, streams: streams) { rpc in
        try await rpc.executeThenClose { input, output in
            var data = Data()
            for try await frame in input {
                if let bytes = try buildKitPayload(frame) { data.append(bytes) }
                if buildKitEnd(frame) { break }
            }
            #expect(data == Data([42]))
            try await output.write(
                .headers(
                    .init(
                        headers: HPACKHeaders([
                            (":status", "200"), ("content-type", "application/grpc"),
                        ]))))
            try await output.write(buildKitData(payload))
            try await buildKitStatus(output)
            try await rpc.channel.closeFuture.get()
        }
    }
    let client = try await BuildKitLink.make(on: group.next(), mode: .client, streams: streams)
    let proxy = try await BuildKitLink.make(on: group.next(), mode: .server, streams: streams) { rpc in
        try await forwardBuildKitRPC(rpc, to: native, exports: nil)
    }
    do {
        try await runBuildKitLinks(
            [client, proxy, native, daemon], streams: streams,
            operations: [
                { try await relayBuildKitBytes(client.raw, proxy.raw) },
                { try await relayBuildKitBytes(native.raw, daemon.raw) },
                {
                    try await withThrowingTaskGroup(of: Void.self) { requests in
                        for _ in 0..<16 {
                            requests.addTask {
                                let rpc = try await client.open()
                                try await rpc.executeThenClose { input, output in
                                    try await output.write(buildKitHeaders("/fixture/Unary"))
                                    try await output.write(buildKitData(Data([42]), end: true))
                                    try await Task.sleep(for: .milliseconds(25))
                                    var status: String?
                                    var received = Data()
                                    for try await frame in input {
                                        if let bytes = try buildKitPayload(frame) { received.append(bytes) }
                                        if case .headers(let headers) = frame {
                                            status = headers.headers.first(name: "grpc-status") ?? status
                                        }
                                    }
                                    #expect(status == "0")
                                    #expect(received == payload)
                                }
                            }
                        }
                        try await requests.waitForAll()
                    }
                },
            ])
        try await group.shutdownGracefully()
    } catch {
        streams.beginShutdown()
        await client.close()
        await proxy.close()
        await native.close()
        await daemon.close()
        await streams.waitUntilDrained()
        try? await group.shutdownGracefully()
        throw error
    }
}

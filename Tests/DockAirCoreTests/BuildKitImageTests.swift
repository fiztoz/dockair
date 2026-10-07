import CryptoKit
import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import NIOPosix
import Synchronization
import Testing

@testable import DockAirCore

private func blobDescriptor(_ data: Data, media: String) -> JSON {
    [
        "digest": .string("sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()),
        "size": .integer(Int64(data.count)), "mediaType": .string(media),
    ]
}

private func imageSolve(_ session: String = "fixture", attributes: [(String, String)] = []) -> Data {
    var fields = try! BuildKitField.parse(dockerSolve(session: session))
    fields.append(.string(6, "dockerfile.v0"))
    for (key, value) in attributes {
        fields.append(.init(number: 7, wire: 2, bytes: BuildKitField.encode([.string(1, key), .string(2, value)])))
    }
    return BuildKitField.encode(fields)
}

@Test func nativeImagePolicyPreservesClientOptionsAndRespectsPullAndCustomPolicy() async throws {
    let images = BuildKitImages()
    let descriptor = blobDescriptor(Data("index".utf8), media: "application/vnd.oci.image.index.v1+json")
    let image: JSON = [
        "configuration": ["name": "local:latest", "descriptor": descriptor],
        "buildReference": "registry-1.docker.io/library/local:latest",
    ]
    let original = imageSolve(attributes: [("context:local", "local:caller-context"), ("build-arg:BASE", "local")])
    let (rewritten, session) = try await images.rewrite(original, images: [image])
    let before = try BuildKitField.parse(original)
    let after = try BuildKitField.parse(rewritten)
    #expect(BuildKitField.encode(before) == BuildKitField.encode(after.filter { $0.number != 12 }))
    let policy = try BuildKitField.parse(#require(after.first { $0.number == 12 }).bytes)
    let rules = try policy.filter { $0.number == 2 }.map { try BuildKitField.parse($0.bytes) }
    let selectors = try rules.map { try BuildKitField.parse(#require($0.first { $0.number == 2 }).bytes)[0].string }
    for source in [
        "docker-image://docker.io/library/local:latest",
        "docker-image://docker.io/library/local@" + descriptor["digest"].string,
    ] {
        #expect(
            try selectors.contains {
                try NSRegularExpression(pattern: $0).firstMatch(
                    in: source, range: NSRange(source.startIndex..., in: source)) != nil
            })
    }
    for source in [
        "docker-image://dockerXio/library/local:latest", "docker-image://docker.io/library/local:latest-extra",
        "prefixdocker-image://docker.io/library/local:latest",
    ] {
        #expect(
            try !selectors.contains {
                try NSRegularExpression(pattern: $0).firstMatch(
                    in: source, range: NSRange(source.startIndex..., in: source)) != nil
            })
    }
    #expect(selectors.allSatisfy { !$0.contains("*") })
    for (method, field) in [("Solve", 15), ("ResolveSourceMeta", 8), ("ResolveImageConfig", 8)] {
        let request = BuildKitField.string(501, "preserve").encoded
        let path = buildKitFrontendPrefix + method
        let adapted = try await images.rewriteFrontend(request, path: path, buildRef: "build-ref")
        let nested = try BuildKitField.parse(adapted)
        #expect(nested.first { $0.number == field }?.bytes == after.first { $0.number == 12 }?.bytes)
        #expect(BuildKitField.encode(nested.filter { $0.number != field }) == request)
        #expect(try await images.rewriteFrontend(request, path: path, buildRef: "other") == request)
        let explicit = request + BuildKitField(number: field, wire: 2, bytes: Data([8, 1])).encoded
        #expect(try await images.rewriteFrontend(explicit, path: path, buildRef: "build-ref") == explicit)
    }
    let nestedPull = BuildKitField(
        number: 3, wire: 2,
        bytes: BuildKitField.encode([.string(1, "image-resolve-mode"), .string(2, "pull")])
    ).encoded
    #expect(
        try await images.rewriteFrontend(nestedPull, path: buildKitFrontendPrefix + "Solve", buildRef: "build-ref")
            == nestedPull)
    await #expect(throws: APIError.self) { try await images.rewrite(original, images: [image]) }
    await images.finish(session)
    let pull = imageSolve(attributes: [("image-resolve-mode", "pull")])
    #expect(try await images.rewrite(pull, images: [image]).0 == pull)
    let custom = original + BuildKitField(number: 12, wire: 2, bytes: Data([8, 1])).encoded
    #expect(try await images.rewrite(custom, images: [image]).0 == custom)
    // Modern Buildx uses an empty Control frontend and separate LLBBridge RPCs.
    #expect(try await images.rewrite(dockerSolve(), images: [image]).1 == "fixture")
    await images.finish("fixture")
    let otherFrontend = dockerSolve() + BuildKitField.string(6, "custom.frontend").encoded
    #expect(try await images.rewrite(otherFrontend, images: [image]).1 == nil)
}

@Test(arguments: [0, 1, 2, 3, 4, 5], [false, true])
func nativeImageSessionAuthorizesBlobsAndStreamsExactRanges(mode: Int, digestReference: Bool) async throws {
    let layer = Data((0..<1_800_000).map { UInt8($0 % 251) })
    let layerDescriptor = blobDescriptor(layer, media: "application/vnd.oci.image.layer.v1.tar+gzip")
    let config = Data("{}".utf8)
    let configDescriptor = blobDescriptor(config, media: "application/vnd.oci.image.config.v1+json")
    let manifest = try JSON.object(["config": configDescriptor, "layers": .array([layerDescriptor])]).data()
    let descriptor = blobDescriptor(manifest, media: "application/vnd.oci.image.manifest.v1+json")
    let runtime = FixtureRuntime()
    await runtime.useImageBlobs([descriptor["digest"].string: manifest, layerDescriptor["digest"].string: layer])
    let images = BuildKitImages()
    let reference = "docker.io/library/local" + (digestReference ? "@" + descriptor["digest"].string : ":latest")
    let (message, session) = try await images.rewrite(
        imageSolve(),
        images: [
            ["configuration": ["name": .string(reference), "descriptor": descriptor]]
        ])
    let fields = try BuildKitField.parse(message)
    let policy = try BuildKitField.parse(#require(fields.first { $0.number == 12 }).bytes)
    let rule = try BuildKitField.parse(#require(policy.first { $0.number == 2 }).bytes)
    let update = try BuildKitField.parse(#require(rule.first { $0.number == 3 }).bytes)
    let attributes = try update.filter { $0.number == 2 }.map { try BuildKitField.parse($0.bytes) }
    let storeID = try #require(attributes.first { $0[0].string == "oci.store" })[1].string
    // Blobs become readable only through descriptors reachable from the image.
    await #expect(throws: APIError.self) {
        try await images.descriptor(session: "fixture", storeID: storeID, digest: layerDescriptor["digest"].string)
    }
    try await images.prepare("fixture", runtime: runtime)
    #expect(
        try await images.descriptor(session: "fixture", storeID: storeID, digest: layerDescriptor["digest"].string)
            == layerDescriptor)
    let metadataReads = await runtime.imageBlobReads
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let streams = HTTPConnections(maxConnections: 10)
    let client = try await BuildKitLink.make(on: group.next(), mode: .client, streams: streams)
    let server = try await BuildKitLink.make(on: group.next(), mode: .server, streams: streams) { rpc in
        try await forwardBuildKitRPC(
            rpc, to: client, exports: nil, session: "fixture", images: images, runtime: runtime)
    }
    let status = Mutex<String?>(nil)
    let received = Mutex<[Data]>([])
    if mode == 4 { await images.finish(session) }
    let operation = Task {
        try await runBuildKitLinks(
            [client, server], streams: streams,
            operations: [
                { try await relayBuildKitBytes(client.raw, server.raw) },
                {
                    if mode == 1 {
                        // Go gRPC emits bandwidth probes during large transfers.
                        // Its normal burst exceeds NIO's web-server default.
                        for value in 0..<300 {
                            try await client.channel.writeAndFlush(
                                HTTP2Frame(
                                    streamID: .rootStream,
                                    payload: .ping(HTTP2PingData(withInteger: UInt64(value)), ack: false))
                            ).get()
                        }
                    }
                    let rpc = try await client.open()
                    try await rpc.executeThenClose { input, output in
                        let digest =
                            mode == 2 ? "sha256:" + String(repeating: "0", count: 64) : layerDescriptor["digest"].string
                        let offset: UInt64 = mode == 3 ? UInt64.max : 3
                        let path = buildKitContentPrefix + (mode == 0 ? "Info" : (mode == 5 ? "Delete" : "Read"))
                        try await output.write(
                            buildKitHeaders(path, metadata: [("buildkit-attachable-store-id", "oci:" + storeID)]))
                        try await output.write(
                            buildKitData(
                                BuildKitMessages.frame(
                                    BuildKitField.encode([
                                        .string(1, digest),
                                        .init(number: 2, wire: 0, bytes: BuildKitField.varint(offset)),
                                        .init(number: 3, wire: 0, bytes: BuildKitField.varint(1_700_000)),
                                    ])), end: true))
                        var messages = BuildKitMessages()
                        for try await frame in input {
                            if let bytes = try buildKitPayload(frame) {
                                for message in try messages.append(bytes) { received.withLock { $0.append(message) } }
                            }
                            if case .headers(let headers) = frame,
                                let value = headers.headers.first(name: "grpc-status")
                            {
                                status.withLock { $0 = value }
                            }
                        }
                    }
                },
            ])
    }
    do {
        try await operation.value
        #expect(status.withLock { $0 } == ["0", "0", "5", "3", "5", "12"][mode])
        if mode == 1 {
            var result = Data()
            var expectedOffset: UInt64 = 3
            for message in received.withLock({ $0 }) {
                let fields = try BuildKitField.parse(message)
                let offset = try #require(fields.first { $0.number == 1 })
                #expect(offset.bytes == BuildKitField.varint(expectedOffset))
                let data = try #require(fields.first { $0.number == 2 }).bytes
                #expect(data.count <= 65536)
                result.append(data)
                expectedOffset += UInt64(data.count)
            }
            #expect(result == layer.subdata(in: 3..<1_700_003))
        }
        if mode >= 2 { #expect(await runtime.imageBlobReads == metadataReads) }
        await images.finish(session)
        await #expect(throws: APIError.self) {
            try await images.descriptor(session: "fixture", storeID: storeID, digest: descriptor["digest"].string)
        }
        try await group.shutdownGracefully()
    } catch {
        operation.cancel()
        streams.beginShutdown()
        await client.close()
        await server.close()
        _ = try? await operation.value
        try? await group.shutdownGracefully()
        throw error
    }
}

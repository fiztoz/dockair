import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import NIOPosix
import Synchronization
import Testing

@testable import DockAirCore

@Test func dockerBuildKitUpgradesValidateBeforeNativeWork() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = await buildKitFixture()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    for request in [
        try Request(method: "POST", uri: "/grpc"),
        try Request(method: "POST", uri: "/grpc?unknown=1", headers: ["upgrade": "h2c"]),
        try Request(method: "POST", uri: "/grpc", headers: ["upgrade": "h2c"], body: Data([1])),
        try Request(method: "POST", uri: "/session", headers: ["upgrade": "h2c"]),
    ] { #expect(await gateway.handle(request).status == 400) }
    #expect(await runtime.executionCount == 0)
}

@Test func dockerBuildKitImageIDUsesNativeManifestIdentity() throws {
    func entry(_ key: String, _ value: String) -> BuildKitField {
        .init(number: 1, wire: 2, bytes: BuildKitField.encode([.string(1, key), .string(2, value)]))
    }
    let manifest = entry("containerimage.digest", "sha256:manifest")
    let config = entry("containerimage.config.digest", "sha256:config")
    let name = entry("image.name", "fixture:latest")
    let result = try BuildKitField.parse(
        dockerBuildKitImageID(
            BuildKitField.encode([manifest, config, name]), descriptor: ["digest": "sha256:native-index"]))
    let entries = try result.map { try BuildKitField.parse($0.bytes) }
    let values = Dictionary(uniqueKeysWithValues: entries.map { ($0[0].string, $0[1].string) })
    #expect(values["containerimage.digest"] == "sha256:native-index")
    #expect(values["containerimage.config.digest"] == nil)
    #expect(values["image.name"] == "fixture:latest")
}

@Test func dockerBuildKitConnectionCapacityReleasesAbandonedResponses() throws {
    let capacity = BuildKitCapacity()
    var leases: [BuildKitLease] = []
    leases.append(try capacity.acquire(session: "one"))
    #expect(throws: APIError.self) { try capacity.acquire(session: "one") }
    for _ in 0..<31 { leases.append(try capacity.acquire()) }
    #expect(throws: APIError.self) { try capacity.acquire() }
    leases.removeAll()
    let recovered = try capacity.acquire(session: "one")
    withExtendedLifetime(recovered) {}
}

func dockerSolve(session: String = "fixture", type: String = "moby", attributes: [(String, String)] = []) -> Data {
    let attrs = attributes.map { key, value in
        BuildKitField(number: 2, wire: 2, bytes: BuildKitField.encode([.string(1, key), .string(2, value)]))
    }
    return BuildKitField.encode([
        .string(1, "build-ref"), .string(5, session),
        .init(number: 13, wire: 2, bytes: BuildKitField.encode([.string(1, type)] + attrs)),
        .init(number: 501, wire: 0, bytes: BuildKitField.varint(12345)),
    ])
}

@Test func dockerBuildKitFramesSurviveFragmentationAndRejectMalformedMessages() throws {
    let payload = Data((0..<10000).map { UInt8($0 % 256) })
    let encoded = BuildKitMessages.bytes(payload) + BuildKitMessages.bytes(Data())
    for chunk in [1, 2, 3, 7, 16384] {
        var decoder = BuildKitMessages()
        var messages: [Data] = []
        for start in stride(from: 0, to: encoded.count, by: chunk) {
            messages += try decoder.append(encoded.subdata(in: start..<min(start + chunk, encoded.count)))
        }
        try decoder.finish()
        #expect(try messages.map(BuildKitMessages.unwrap) == [payload, Data()])
    }
    var compressed = BuildKitMessages()
    #expect(throws: APIError.self) { try compressed.append(Data([1, 0, 0, 0, 0])) }
    var large = BuildKitMessages(limit: 10)
    #expect(throws: APIError.self) { try large.append(Data([0, 0, 0, 0, 11])) }
    var truncated = BuildKitMessages()
    _ = try truncated.append(Data([0, 0, 0, 0, 2, 0]))
    #expect(throws: APIError.self) { try truncated.finish() }
    for malformed: Data in [Data([0]), Data([10, 255]), Data([8] + Array(repeating: 255, count: 10)), Data([15])] {
        #expect(throws: APIError.self) { try BuildKitField.parse(malformed) }
    }
}

@Test func dockerBuildKitExportsPreserveFieldsAndRejectUnsupportedSemantics() async throws {
    let exports = BuildKitExports()
    let input = dockerSolve(attributes: [("name", "example:test,example:second"), ("prefer-image-digest", "true")])
    let (rewritten, session) = try await exports.rewrite(input)
    let original = try BuildKitField.parse(input)
    let parsed = try BuildKitField.parse(rewritten)
    #expect(
        BuildKitField.encode(original.filter { $0.number != 13 })
            == BuildKitField.encode(parsed.filter { $0.number != 13 }))
    let exporter = try BuildKitField.parse(#require(parsed.first(where: { $0.number == 13 })).bytes)
    #expect(exporter.first(where: { $0.number == 1 })?.string == "oci")
    let outputAttributes = try exporter.filter { $0.number == 2 }.map {
        try BuildKitField.parse($0.bytes).map(\.string)
    }
    #expect(outputAttributes == [["name", "example:test,example:second"], ["attestation-inline", "true"]])
    #expect(await exports.contains("fixture", exporter: "0"))
    #expect(await exports.contains("fixture", exporter: "1") == false)
    await #expect(throws: APIError.self) { try await exports.rewrite(input) }
    await exports.finish(session)
    #expect(await exports.contains("fixture", exporter: "0") == false)
    for (key, value) in [
        ("push", "true"), ("push-by-digest", "true"), ("store", "false"), ("tar", "false"), ("unpack", "true"),
        ("unknown", "x"),
    ] {
        await #expect(throws: APIError.self) { try await exports.rewrite(dockerSolve(attributes: [(key, value)])) }
    }
    for type in ["local", "oci", "docker"] {
        let file = dockerSolve(type: type)
        #expect(try await exports.rewrite(file).0 == file)
    }
    #expect(await exports.contains("fixture", exporter: "0") == false)
    let image = try #require(original.first { $0.number == 13 })
    let otherFields = original.filter { $0.number != 13 }
    let directory = BuildKitField(number: 13, wire: 2, bytes: BuildKitField.string(1, "local").encoded)
    let tar = BuildKitField(number: 13, wire: 2, bytes: BuildKitField.string(1, "tar").encoded)
    let oci = BuildKitField(number: 13, wire: 2, bytes: BuildKitField.string(1, "oci").encoded)
    for (ordinal, outputFields) in [[image, directory, tar, oci], [oci, image, tar], [directory, tar, image]]
        .enumerated()
    {
        let (rewritten, key) = try await exports.rewrite(BuildKitField.encode(otherFields + outputFields))
        let files = try BuildKitField.parse(rewritten).filter { $0.number == 13 }
        for i in files.indices {
            #expect(await exports.contains("fixture", exporter: String(i)) == (i == ordinal))
            if i != ordinal { #expect(files[i].bytes == outputFields[i].bytes) }
        }
        #expect(await exports.contains("fixture", exporter: "") == false)
        await exports.finish(key)
    }
    for invalidOutputs in [
        [image, image], [image, .init(number: 13, wire: 2, bytes: BuildKitField.string(1, "image").encoded)],
    ] {
        await #expect(throws: APIError.self) {
            try await exports.rewrite(BuildKitField.encode(otherFields + invalidOutputs))
        }
    }
    // Older clients use the deprecated exporter/attribute fields.
    let legacy = BuildKitField.encode([.string(1, "ref"), .string(5, "legacy"), .string(3, "moby")])
    let legacyResult = try await exports.rewrite(legacy)
    #expect(try BuildKitField.parse(legacyResult.0).first(where: { $0.number == 3 })?.string == "oci")
    await exports.finish(legacyResult.1)
}

@Test(arguments: [true, false]) func dockerBuildKitWorkerCapabilitiesRetainNativeIdentity(hasSnapshotter: Bool)
    async throws
{
    let label = BuildKitField(
        number: 2, wire: 2,
        bytes: BuildKitField.encode([
            .string(1, "org.mobyproject.buildkit.worker.snapshotter"), .string(2, "overlayfs"),
        ]))
    let keep = BuildKitField(
        number: 2, wire: 2, bytes: BuildKitField.encode([.string(1, "other"), .string(2, "value")]))
    let worker = BuildKitField.encode(
        [.string(1, "worker-id"), keep, .string(3, "platform-placeholder")] + (hasSnapshotter ? [label] : []))
    let response = BuildKitMessages.frame(BuildKitField(number: 1, wire: 2, bytes: worker).encoded)
    try await withDockerBuildKitProxy { rpc in
        try await rpc.executeThenClose { input, output in
            for try await frame in input { if buildKitEnd(frame) { break } }
            try await output.write(
                .headers(.init(headers: HPACKHeaders([(":status", "200"), ("content-type", "application/grpc")]))))
            try await output.write(buildKitData(response))
            try await buildKitStatus(output)
            try await rpc.channel.closeFuture.get()
        }
    } run: { client in
        let rpc = try await client.open()
        try await rpc.executeThenClose { input, output in
            try await output.write(buildKitHeaders("/moby.buildkit.v1.Control/ListWorkers"))
            try await output.write(buildKitData(BuildKitMessages.frame(Data()), end: true))
            var received = Data()
            for try await frame in input {
                if let bytes = try buildKitPayload(frame) { received.append(bytes) }
            }
            #expect(received == response)
        }
        #expect(try await buildKitWorkerDirectPush(client) == hasSnapshotter)

    }
}

private func withDockerBuildKitProxy(
    worker: @escaping @Sendable (BuildKitRPC) async throws -> Void,
    run: @escaping @Sendable (BuildKitLink) async throws -> Void
) async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let streams = HTTPConnections(maxConnections: 8)
    let native = try await BuildKitLink.make(on: group.next(), mode: .client, streams: streams)
    let daemon = try await BuildKitLink.make(on: group.next(), mode: .server, streams: streams, receive: worker)
    let client = try await BuildKitLink.make(on: group.next(), mode: .client, streams: streams)
    let exports = BuildKitExports()
    let proxy = try await BuildKitLink.make(on: group.next(), mode: .server, streams: streams) { rpc in
        try await forwardBuildKitRPC(rpc, to: native, exports: exports)
    }
    do {
        try await runBuildKitLinks(
            [native, daemon, client, proxy], streams: streams,
            operations: [
                { try await relayBuildKitBytes(native.raw, daemon.raw) },
                { try await relayBuildKitBytes(client.raw, proxy.raw) },
                { try await run(client) },
            ])
    } catch {
        try await group.shutdownGracefully()
        throw error
    }
    try await group.shutdownGracefully()
}

private func decodedBuildKitExporters(_ solve: Data) throws -> [(type: String, options: [String: String])] {
    try BuildKitField.parse(solve).filter { $0.number == 13 }.map { field in
        let exporter = try BuildKitField.parse(field.bytes)
        let type = try #require(exporter.first { $0.number == 1 }?.string)
        var options: [String: String] = [:]
        for attribute in exporter where attribute.number == 2 {
            let entry = try BuildKitField.parse(attribute.bytes)
            let key = try #require(entry.first { $0.number == 1 }?.string)
            options[key] = entry.first { $0.number == 2 }?.string
        }
        return (type, options)
    }
}

@Test func dockerBuildKitDirectPushStoresLocallyAndReturnsTheRegistryDescriptor() async throws {
    let exports = BuildKitExports()
    let names = "registry.invalid/demo:first,registry.invalid/demo:second"
    let input = try BuildKitField.parse(
        dockerSolve(attributes: [
            ("push", "true"), ("unpack", "false"), ("name", names), ("registry.insecure", "true"),
            ("prefer-image-digest", "true"), ("compression", "gzip"),
        ]))
    let directory = BuildKitField(number: 13, wire: 2, bytes: BuildKitField.string(1, "local").encoded)
    let tar = BuildKitField(number: 13, wire: 2, bytes: BuildKitField.string(1, "tar").encoded)
    let (solve, session) = try await exports.rewrite(BuildKitField.encode([directory] + input + [tar]))
    let outputs = try decodedBuildKitExporters(solve)
    #expect(outputs.map(\.type) == ["local", "oci", "tar", "image"])
    #expect(outputs[1].options == ["name": names, "attestation-inline": "true", "compression": "gzip"])
    #expect(
        outputs[3].options
            == outputs[1].options.merging(["push": "true", "store": "false", "registry.insecure": "true"]) { _, rhs in
                rhs
            })
    let owner = try #require(session)
    let claimed = try #require(await exports.claim(owner, exporter: "1"))
    #expect(await exports.contains(owner, exporter: "0") == false)
    #expect(await exports.contains(owner, exporter: "2") == false)
    let remote = try dockerBuildKitImageID(Data(), descriptor: ["digest": "sha256:registry-manifest"])
    await #expect(throws: APIError.self) { try await exports.solveResponse(remote, session: owner) }
    try await exports.imported(owner, ref: claimed, descriptor: ["digest": "sha256:apple-index"])
    #expect(try await exports.solveResponse(remote, session: owner) == remote)
}

@Test func dockerBuildKitDelegatesLegacyPushAndCanPublishWithoutALocalTag() async throws {
    let exports = BuildKitExports()
    let direct = dockerSolve(attributes: [("name", "registry.invalid/test:dev"), ("push", "true")])
    let (fallback, owner) = try await exports.rewrite(direct) { false }
    #expect(try decodedBuildKitExporters(fallback).map(\.type) == ["oci"])
    await exports.finish(owner)
    let noStore = dockerSolve(attributes: [("name", "registry.invalid/test:dev"), ("push", "true"), ("store", "false")])
    let (publish, session) = try await exports.rewrite(noStore)
    #expect(session == nil)
    #expect(try decodedBuildKitExporters(publish).map(\.type) == ["image"])
    #expect(await exports.contains("fixture", exporter: "0") == false)
    await #expect(throws: APIError.self) { try await exports.rewrite(noStore) { false } }
    let file = BuildKitField(number: 13, wire: 2, bytes: BuildKitField.string(1, "oci").encoded)
    await #expect(throws: APIError.self) { try await exports.rewrite(noStore + file.encoded) }
    await #expect(throws: APIError.self) {
        try await exports.rewrite(direct) { throw APIError(503, "worker unavailable") }
    }
    #expect(await exports.contains("fixture", exporter: "0") == false)
    await #expect(throws: APIError.self) {
        try await exports.rewrite(
            dockerSolve(attributes: [("name", "registry.invalid/test:dev"), ("registry.insecure", "true")]))
    }
}

@Test func dockerBuildKitLegacySolveCanDirectlyPublishWithoutLosingTheArchive() async throws {
    let exports = BuildKitExports()
    let original = try BuildKitField.parse(
        dockerSolve(attributes: [("name", "registry.invalid/demo:dev"), ("push", "true")]))
    let exporter = try BuildKitField.parse(#require(original.first { $0.number == 13 }).bytes)
    var legacy = original.filter { $0.number != 13 }
    legacy.append(.string(3, "moby"))
    legacy += exporter.filter { $0.number == 2 }.map { .init(number: 4, wire: $0.wire, bytes: $0.bytes) }
    let (rewritten, session) = try await exports.rewrite(BuildKitField.encode(legacy))
    let fields = try BuildKitField.parse(rewritten)
    #expect(!fields.contains { $0.number == 3 || $0.number == 4 })
    #expect(try decodedBuildKitExporters(rewritten).map(\.type) == ["oci", "image"])
    let owner = try #require(session)
    #expect(await exports.contains(owner, exporter: "0"))
    #expect(await exports.contains(owner, exporter: "") == false)
}

@Test func dockerBuildKitStorelessPushKeepsFilesystemOutputOrdinalsAndRegistryMetadata() async throws {
    let local = BuildKitField(number: 13, wire: 2, bytes: BuildKitField.string(1, "local").encoded)
    let tar = BuildKitField(number: 13, wire: 2, bytes: BuildKitField.string(1, "tar").encoded)
    let solve =
        local.encoded
        + dockerSolve(attributes: [("name", "registry.invalid/demo:dev"), ("push", "true"), ("store", "false")])
        + tar.encoded
    let digest = "sha256:" + String(repeating: "6", count: 64)
    let receipt = try dockerBuildKitImageID(
        Data(),
        descriptor: ["digest": .string(digest), "mediaType": "application/vnd.oci.image.manifest.v1+json", "size": 281])
    let label = BuildKitField(
        number: 2, wire: 2,
        bytes: BuildKitField.encode([
            .string(1, "org.mobyproject.buildkit.worker.snapshotter"), .string(2, "overlayfs"),
        ]))
    let workers = BuildKitField(number: 1, wire: 2, bytes: label.encoded).encoded
    try await withDockerBuildKitProxy { rpc in
        try await rpc.executeThenClose { input, output in
            var path = ""
            var payload = BuildKitMessages()
            var requests: [Data] = []
            for try await frame in input {
                if case .headers(let header) = frame { path = header.headers.first(name: ":path") ?? "" }
                if let data = try buildKitPayload(frame) { requests += try payload.append(data) }
                if buildKitEnd(frame) { break }
            }
            let solveRPC = path == "/moby.buildkit.v1.Control/Solve"
            if solveRPC {
                let rewritten = try #require(requests.first)
                let outputs = try decodedBuildKitExporters(rewritten)
                #expect(outputs.map(\.type) == ["local", "image", "tar"])
                #expect(outputs[1].options["push"] == "true")
                #expect(outputs[1].options["store"] == "false")
            } else {
                #expect(path == "/moby.buildkit.v1.Control/ListWorkers")
            }
            try await output.write(
                .headers(.init(headers: HPACKHeaders([(":status", "200"), ("content-type", "application/grpc")]))))
            try await output.write(buildKitData(BuildKitMessages.frame(solveRPC ? receipt : workers)))
            try await buildKitStatus(output)
            try await rpc.channel.closeFuture.get()
        }
    } run: { client in
        let rpc = try await client.open()
        try await rpc.executeThenClose { input, output in
            try await output.write(buildKitHeaders("/moby.buildkit.v1.Control/Solve"))
            try await output.write(buildKitData(BuildKitMessages.frame(solve), end: true))
            var received = Data()
            var status: String?
            for try await frame in input {
                if let bytes = try buildKitPayload(frame) { received.append(bytes) }
                if case .headers(let header) = frame { status = header.headers.first(name: "grpc-status") }
            }
            #expect(received == BuildKitMessages.frame(receipt))
            #expect(status == "0")
        }
    }
}

@Test func dockerBuildKitNativeImageLoadPreservesWorkerAttestationsAndCacheOptions() async throws {
    let exports = BuildKitExports()
    let frontend = BuildKitField(
        number: 7, wire: 2,
        bytes: BuildKitField.encode([
            .string(1, "attest:provenance"), .string(2, "mode=min,inline-only=true"),
        ]))
    let cache = BuildKitField(
        number: 8, wire: 2,
        bytes: BuildKitField(
            number: 4, wire: 2, bytes: BuildKitField.string(1, "local").encoded
        ).encoded)
    let original =
        dockerSolve(attributes: [
            ("name", "demo:one"), ("store", "true"), ("attestation-inline", "false"),
            ("oci-artifact", "true"), ("annotation-index.org.example.build", "green"),
        ]) + BuildKitField.encode([frontend, cache])
    let (rewritten, session) = try await exports.rewrite(original)
    let fields = try BuildKitField.parse(rewritten)
    #expect(fields.first(where: { $0.number == 7 })?.bytes == frontend.bytes)
    #expect(fields.first(where: { $0.number == 8 })?.bytes == cache.bytes)
    let exporter = try BuildKitField.parse(#require(fields.first(where: { $0.number == 13 })).bytes)
    let attributes = try exporter.filter { $0.number == 2 }.map { try BuildKitField.parse($0.bytes).map(\.string) }
    #expect(
        attributes == [
            ["name", "demo:one"], ["attestation-inline", "false"], ["oci-artifact", "true"],
            ["annotation-index.org.example.build", "green"],
        ])
    await exports.finish(session)
}

@Test func dockerBuildKitRejectsLateAndDuplicateImportCompletion() async throws {
    let exports = BuildKitExports()
    _ = try await exports.rewrite(dockerSolve())
    await #expect(throws: APIError.self) { try await exports.descriptor("fixture") }
    let old = try #require(await exports.claim("fixture", exporter: "0"))
    await #expect(throws: APIError.self) { try await exports.claim("fixture", exporter: "0") }
    await exports.finish("fixture")
    // Even reusing the client's build ref cannot authorize an old import.
    _ = try await exports.rewrite(dockerSolve())
    await #expect(throws: APIError.self) {
        try await exports.imported("fixture", ref: old, descriptor: ["digest": "sha256:old"])
    }
    let current = try #require(await exports.claim("fixture", exporter: "0"))
    try await exports.imported("fixture", ref: current, descriptor: ["digest": "sha256:current"])
    #expect(try await exports.descriptor("fixture")["digest"].string == "sha256:current")
    await exports.finish("fixture")
}

@Test(arguments: [0, 1, 2, 3])
func dockerBuildKitImportAcknowledgesCompletionAndErrors(mode: Int) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.pauseImageLoad()
    let exports = BuildKitExports()
    _ = try await exports.rewrite(dockerSolve())
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let streams = HTTPConnections(maxConnections: 10)
    let client = try await BuildKitLink.make(on: group.next(), mode: .client, streams: streams)
    let server = try await BuildKitLink.make(on: group.next(), mode: .server, streams: streams) { rpc in
        try await forwardBuildKitRPC(rpc, to: client, exports: exports, session: "fixture", exportSpool: directory) {
            data in
            _ = try await loadImageExport(data, parent: directory, runtime: runtime)
            if mode == 1 { throw APIError(502, "fixture-import-failed") }
            return ["digest": "sha256:fixture-index"]
        }
    }
    let finished = Mutex(false)
    let result = Mutex<String?>(nil)
    let stopped = Mutex(false)
    let operation = Task {
        defer { stopped.withLock { $0 = true } }
        try await runBuildKitLinks(
            [client, server], streams: streams,
            operations: [
                { try await relayBuildKitBytes(client.raw, server.raw) },
                {
                    let rpc = try await client.open()
                    try await rpc.executeThenClose { input, output in
                        try await output.write(buildKitHeaders("/moby.filesync.v1.FileSend/DiffCopy"))
                        try await output.write(buildKitData(BuildKitMessages.bytes(imageLoadArchive()), end: true))
                        for try await frame in input {
                            if case .headers(let headers) = frame,
                                let status = headers.headers.first(name: "grpc-status")
                            {
                                result.withLock { $0 = status }
                            }
                        }
                        finished.withLock { $0 = true }
                    }
                },
            ])
    }
    do {
        try await eventually { await runtime.imageLoadPending }
        #expect(!finished.withLock { $0 })
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory).contains { $0.hasPrefix("archive-") })
        // The export was spooled to disk rather than buffered.
        let spooled = try FileManager.default.contentsOfDirectory(atPath: directory)
            .map { directory + "/" + $0 + "/export.tar" }.filter { FileManager.default.fileExists(atPath: $0) }
        #expect(try spooled.map { try Data(contentsOf: URL(fileURLWithPath: $0)) } == [imageLoadArchive()])
        if mode == 2 { operation.cancel() }
        if mode == 3 { try await client.channel.close() }
        if mode >= 2 {
            try await Task.sleep(for: .milliseconds(100))
            #expect(!stopped.withLock { $0 })
        }
        await runtime.releaseImageLoad()
        if mode < 2 {
            try await operation.value
            #expect(result.withLock { $0 } == (mode == 1 ? "13" : "0"))
        } else {
            _ = try? await operation.value
        }
        #expect(await runtime.loadedImageArchives.count == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory).allSatisfy { !$0.hasPrefix("archive-") })
        try await group.shutdownGracefully()
    } catch {
        await runtime.releaseImageLoad()
        operation.cancel()
        _ = try? await operation.value
        try? await group.shutdownGracefully()
        throw error
    }
}

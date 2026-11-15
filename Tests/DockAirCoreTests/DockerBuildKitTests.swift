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
    let input = dockerSolve(attributes: [("name", "example:test,example:second")])
    let (rewritten, session) = try await exports.rewrite(input)
    let original = try BuildKitField.parse(input)
    let parsed = try BuildKitField.parse(rewritten)
    #expect(
        BuildKitField.encode(original.filter { $0.number != 13 })
            == BuildKitField.encode(parsed.filter { $0.number != 13 }))
    let exporter = try BuildKitField.parse(#require(parsed.first(where: { $0.number == 13 })).bytes)
    #expect(exporter.first(where: { $0.number == 1 })?.string == "docker")
    #expect(await exports.contains("fixture", exporter: "0"))
    #expect(await exports.contains("fixture", exporter: "1") == false)
    await #expect(throws: APIError.self) { try await exports.rewrite(input) }
    await exports.finish(session)
    #expect(await exports.contains("fixture", exporter: "0") == false)
    for (key, value) in [("push", "true"), ("tar", "false"), ("unpack", "true"), ("unknown", "x")] {
        await #expect(throws: APIError.self) { try await exports.rewrite(dockerSolve(attributes: [(key, value)])) }
    }
    let local = dockerSolve(type: "local")
    #expect(try await exports.rewrite(local).0 == local)
    #expect(await exports.contains("fixture", exporter: "0") == false)
    var multiple = original
    multiple.append(.init(number: 13, wire: 2, bytes: BuildKitField.string(1, "local").encoded))
    let multipleMessage = BuildKitField.encode(multiple)
    await #expect(throws: APIError.self) { try await exports.rewrite(multipleMessage) }
    // Older clients use the deprecated exporter/attribute fields.
    let legacy = BuildKitField.encode([.string(1, "ref"), .string(5, "legacy"), .string(3, "moby")])
    let legacyResult = try await exports.rewrite(legacy)
    #expect(try BuildKitField.parse(legacyResult.0).first(where: { $0.number == 3 })?.string == "docker")
    await exports.finish(legacyResult.1)
}

@Test func dockerBuildKitWorkerCapabilitiesRetainNativeIdentity() throws {
    let label = BuildKitField(
        number: 2, wire: 2,
        bytes: BuildKitField.encode([
            .string(1, "org.mobyproject.buildkit.worker.snapshotter"), .string(2, "overlayfs"),
        ]))
    let keep = BuildKitField(
        number: 2, wire: 2, bytes: BuildKitField.encode([.string(1, "other"), .string(2, "value")]))
    let worker = BuildKitField.encode([.string(1, "worker-id"), label, keep, .string(3, "platform-placeholder")])
    let message = BuildKitField(number: 1, wire: 2, bytes: worker).encoded
    let rewritten = try BuildKitField.parse(dockerBuildKitWorkers(message))
    let result = try BuildKitField.parse(#require(rewritten.first).bytes)
    #expect(
        BuildKitField.encode(result)
            == BuildKitField.encode([.string(1, "worker-id"), keep, .string(3, "platform-placeholder")]))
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

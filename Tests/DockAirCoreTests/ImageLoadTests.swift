import Foundation
import Synchronization
import Testing

@testable import DockAirCore

func imageLoadArchive(
    layout: String = #"{"imageLayoutVersion":"1.0.0"}"#,
    index: String = #"{"schemaVersion":2,"manifests":[{"digest":"sha256:fixture"}]}"#,
    blob: String = "opaque image blob"
) -> Data {
    tarEntry(name: "oci-layout", content: layout, end: false)
        + tarEntry(name: "index.json", content: index, end: false)
        + tarEntry(name: "blobs/sha256/fixture", content: blob)
}

@Test(arguments: [false, true])
func imageLoadRetainsStagingUntilNativeImportFinishes(disconnectFirst: Bool) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.pauseImageLoad()
    let state = directory + "/state"
    let gateway = Gateway(store: try Store(directory: state), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    let archive = directory + "/image.tar"
    try imageLoadArchive().write(to: URL(fileURLWithPath: archive))
    let stopped = Mutex(false)
    let client = Task {
        try await ProcessRunner(binary: "/usr/bin/curl").run(
            [
                "--silent", "--show-error", "--unix-socket", server.socket,
                "--data-binary", "@" + archive, "http://localhost/v1.45/images/load",
            ], timeout: .seconds(60))
    }
    do {
        try await eventually { await runtime.imageLoadPending }
        if disconnectFirst {
            client.cancel()
            _ = try? await client.value
        }
        let stopping = Task {
            await server.stop()
            stopped.withLock { $0 = true }
        }
        try await eventually { await gateway.closing }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!stopped.withLock { $0 })
        #expect(try FileManager.default.contentsOfDirectory(atPath: state).contains { $0.hasPrefix("archive-") })
        // The native fixture ignores cancellation and only reads the file after
        // release. Shutdown must keep the staging owner alive throughout.
        await runtime.releaseImageLoad()
        await stopping.value
        _ = try? await client.value
        #expect(await runtime.loadedImageArchives.count == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: state).allSatisfy { !$0.hasPrefix("archive-") })
    } catch {
        await runtime.releaseImageLoad()
        client.cancel()
        _ = try? await client.value
        await server.stop()
        throw error
    }
}

@Test func imageLoadRejectsInvalidArchivesBeforeNativeImport() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    for (query, body, status) in [
        ("?platform=linux/arm64", imageLoadArchive(), 501),
        ("?quiet=perhaps", imageLoadArchive(), 400),
        // A classic archive is converted, so an empty manifest is a client error rather than an unsupported format.
        ("", tarEntry(name: "manifest.json", content: "[]"), 400),
        ("", tarEntry(name: "repositories", content: "{}"), 501),
        ("", tarEntry(name: "unrelated", content: "x"), 501),
        ("", imageLoadArchive(layout: #"{"imageLayoutVersion":"2.0.0"}"#), 501),
        ("", imageLoadArchive(layout: "{"), 400),
        ("", imageLoadArchive(index: "{"), 400),
        ("", imageLoadArchive(index: #"{"schemaVersion":2,"manifests":[]}"#), 400),
        ("", imageLoadArchive(index: String(repeating: " ", count: (1 << 20) + 1)), 400),
        ("", tarEntry(name: "../escape", content: "no"), 400),
        ("", tarEntry(name: "oci-layout", content: "", type: 50), 501),
    ] {
        let response = await gateway.handle(try Request(method: "POST", uri: "/images/load" + query, body: body))
        #expect(response.status == status, "\(String(decoding: response.body, as: UTF8.self))")
    }
    #expect(await runtime.loadedImageArchives.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).allSatisfy { !$0.hasPrefix("archive-") })
}

@Test func imageLoadAbandonedResponseReleasesStagingWithoutImporting() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    var response: Response? = await gateway.handle(
        try Request(method: "POST", uri: "/images/load", body: imageLoadArchive()))
    #expect(response?.status == 200 && response?.stream != nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).contains { $0.hasPrefix("archive-") })
    #expect(await runtime.loadedImageArchives.isEmpty)
    response = nil
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).allSatisfy { !$0.hasPrefix("archive-") })
}

@Test func imageLoadDockerCLIHandlesLargeArchivesQuietAndStreamedErrors() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    do {
        // Exceeds the ordinary HTTP JSON limit. The fixture intentionally treats
        // blob bytes as opaque; native integration verifies the real image graph.
        let blob = String(repeating: "x", count: 2 << 20)
        let archive = directory + "/image.tar"
        try imageLoadArchive(blob: blob).write(to: URL(fileURLWithPath: archive))
        let loaded = try await docker.run(["image", "load", "--input", archive])
        #expect(loaded.code == 0, "\(String(decoding: loaded.stdout + loaded.stderr, as: UTF8.self))")
        #expect(
            String(decoding: loaded.stdout, as: UTF8.self).contains("Loaded image: docker.io/library/loaded:latest"))
        let uploaded = try #require(await runtime.loadedImageArchives.first)
        let contents = directory + "/unpacked"
        try privateDirectory(contents)
        try extractBuild(uploaded, to: contents)
        #expect(try String(contentsOfFile: contents + "/blobs/sha256/fixture", encoding: .utf8) == blob)

        _ = try await ProcessRunner(binary: "/usr/bin/gzip").checked(["--keep", archive])
        let quiet = try await docker.run(["image", "load", "--quiet", "--input", archive + ".gz"])
        #expect(quiet.code == 0)
        #expect(String(decoding: quiet.stdout, as: UTF8.self).contains("Loaded image: docker.io/library/loaded:latest"))
        #expect(!String(decoding: quiet.stdout + quiet.stderr, as: UTF8.self).contains("Loading image archive"))
        await runtime.setImageLoadFailure()
        let failed = try await docker.run(["image", "load", "--input", archive])
        #expect(failed.code != 0)
        #expect(String(decoding: failed.stdout + failed.stderr, as: UTF8.self).contains("fixture image load failure"))
        #expect(await runtime.loadedImageArchives.count == 3)
        await server.stop()
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: directory + "/state").allSatisfy {
                !$0.hasPrefix("archive-")
            })
    } catch {
        await server.stop()
        throw error
    }
}

@Test func writeChunkedSplitsSlicesBelowInt32MaxWithoutCopying() throws {
    #expect(extractWriteChunkBytes > 0 && extractWriteChunkBytes <= Int(Int32.max))

    let backing = Data((0..<20).map(UInt8.init))
    // Non-zero startIndex mirrors `data[content]` slices from a memory-mapped archive.
    let nonAligned = backing[3..<13]
    var sizes: [Int] = []
    var assembled = Data()
    try writeChunked(nonAligned, chunkSize: 4) { chunk in
        sizes.append(chunk.count)
        assembled.append(chunk)
    }
    #expect(sizes == [4, 4, 2])
    #expect(assembled == Data(nonAligned))

    let aligned = backing[4..<12]
    sizes = []
    assembled = Data()
    try writeChunked(aligned, chunkSize: 4) { chunk in
        sizes.append(chunk.count)
        assembled.append(chunk)
    }
    #expect(sizes == [4, 4])
    #expect(assembled == Data(aligned))

    sizes = []
    try writeChunked(Data(), chunkSize: 4) { sizes.append($0.count) }
    try writeChunked(backing[5..<5], chunkSize: 4) { sizes.append($0.count) }
    #expect(sizes.isEmpty)

    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    for (name, slice, chunkSize) in [
        ("non-aligned", nonAligned, 4),
        ("aligned", aligned, 4),
        ("empty", backing[5..<5], 4),
    ] {
        let path = directory + "/" + name
        FileManager.default.createFile(atPath: path, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try writeChunked(slice, to: handle, chunkSize: chunkSize)
        try handle.close()
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data(slice))
    }
}

@Test func extractBuildWritesMultiChunkEntriesFromMappedArchive() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let nonAligned = String(repeating: "abcde", count: 10) + "xyz"  // 53 bytes
    let aligned = String(repeating: "0123456", count: 4)  // 28 bytes (4 * 7)
    let archiveBytes =
        tarEntry(name: "blobs/non-aligned", content: nonAligned, end: false)
        + tarEntry(name: "blobs/aligned", content: aligned, end: false)
        + tarEntry(name: "blobs/empty", content: "")
    let archivePath = directory + "/export.tar"
    try archiveBytes.write(to: URL(fileURLWithPath: archivePath))
    let mapped = try Data(contentsOf: URL(fileURLWithPath: archivePath), options: .alwaysMapped)
    let output = directory + "/contents"
    try privateDirectory(output)
    try extractBuild(mapped, to: output, writeChunkSize: 7)
    #expect(try String(contentsOfFile: output + "/blobs/non-aligned", encoding: .utf8) == nonAligned)
    #expect(try String(contentsOfFile: output + "/blobs/aligned", encoding: .utf8) == aligned)
    #expect(try Data(contentsOf: URL(fileURLWithPath: output + "/blobs/empty")).isEmpty)
}

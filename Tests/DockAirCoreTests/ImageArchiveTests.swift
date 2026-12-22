import ContainerizationOCI
import Foundation
import Testing

@testable import DockAirCore

private let indexType = "application/vnd.oci.image.index.v1+json"
private let manifestType = "application/vnd.oci.image.manifest.v1+json"

private func descriptor(_ type: String, _ blob: (digest: String, size: Int64), architecture: String? = nil) -> JSON {
    var result: JSON = [
        "mediaType": .string(type), "digest": .string(blob.digest), "size": .integer(blob.size),
    ]
    if let architecture { result["platform"] = ["os": "linux", "architecture": .string(architecture)] }
    return result
}

/// Writes a one-layer image for `architecture` and returns its manifest descriptor.
private func writePlatform(_ architecture: String, layer: Data, blobs: String) throws -> JSON {
    let layerBlob = try writeBlob(layer, blobs: blobs)
    let config: JSON = [
        "os": "linux", "architecture": .string(architecture), "config": [:],
        "rootfs": ["type": "layers", "diff_ids": [.string(layerBlob.digest)]],
    ]
    let configBlob = try writeBlob(try config.data(), blobs: blobs)
    let manifest: JSON = [
        "schemaVersion": 2, "mediaType": .string(manifestType),
        "config": descriptor("application/vnd.oci.image.config.v1+json", configBlob),
        "layers": [descriptor("application/vnd.oci.image.layer.v1.tar", layerBlob)],
    ]
    return descriptor(manifestType, try writeBlob(try manifest.data(), blobs: blobs), architecture: architecture)
}

private func writeIndex(_ manifests: [JSON], blobs: String) throws -> JSON {
    let index: JSON = ["schemaVersion": 2, "mediaType": .string(indexType), "manifests": .array(manifests)]
    return descriptor(indexType, try writeBlob(try index.data(), blobs: blobs))
}

/// The descriptor of a platform that was never pulled.
private func absentPlatform(_ architecture: String) -> JSON {
    descriptor(manifestType, ("sha256:" + String(repeating: "a", count: 64), 400), architecture: architecture)
}

@Test func imageArchiveKeepsTheIndexAndLeavesOutIncompletePlatforms() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let blobs = directory + "/content/blobs/sha256"
    let store = try LocalContentStore(path: URL(fileURLWithPath: directory + "/content"))
    try FileManager.default.createDirectory(atPath: blobs, withIntermediateDirectories: true)
    let arm = try writePlatform("arm64", layer: Data("arm64 layer".utf8), blobs: blobs)
    let incompleteLayer = Data("s390x layer".utf8)
    let incomplete = try writePlatform("s390x", layer: incompleteLayer, blobs: blobs)
    let removed = try writeBlob(incompleteLayer, blobs: blobs).digest
    try FileManager.default.removeItem(atPath: blobs + "/" + (try layoutBlobName(removed)))
    let partial = try writeIndex([absentPlatform("amd64"), arm, incomplete], blobs: blobs)
    let complete = try writeIndex([arm], blobs: blobs)
    let empty = try writeIndex([absentPlatform("amd64"), incomplete], blobs: blobs)
    func root(_ json: JSON) throws -> Descriptor { try JSONDecoder().decode(Descriptor.self, from: json.data()) }

    let archive = directory + "/images.tar"
    let names = ["registry.test/app:one", "registry.test/app:two", "registry.test/app:three"]
    // Two names of one image, and two images that share a platform, store each blob once.
    try await archiveStoredImages(
        [(names[0], try root(partial)), (names[1], try root(partial)), (names[2], try root(complete))],
        from: store, to: archive)
    let output = directory + "/output"
    try FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)
    let tar = ProcessRunner(binary: "/usr/bin/tar")
    _ = try await tar.checked(["-xf", archive, "-C", output])
    let index = try JSON.decode(Data(contentsOf: URL(fileURLWithPath: output + "/index.json")))
    #expect(
        index["manifests"].array.map { $0["digest"].string }
            == [partial, partial, complete].map { $0["digest"].string })
    for key in [
        "com.apple.containerization.image.name", "io.containerd.image.name", "org.opencontainers.image.ref.name",
    ] {
        #expect(index["manifests"].array.map { $0["annotations"][key].string } == names)
    }
    let armManifest = try JSON.decode(
        Data(contentsOf: URL(fileURLWithPath: blobs + "/" + (try layoutBlobName(arm["digest"].string)))))
    let expected = [partial, complete, arm, armManifest["config"], armManifest["layers"].array[0]]
    let saved = try FileManager.default.contentsOfDirectory(atPath: output + "/blobs/sha256")
    #expect(try Set(saved) == Set(expected.map { try layoutBlobName($0["digest"].string) }))
    for blob in saved {
        #expect(
            FileManager.default.contentsEqual(atPath: output + "/blobs/sha256/" + blob, andPath: blobs + "/" + blob))
    }
    // Docker's names have no "./" prefix. Some readers look for exactly these.
    let entries = String(decoding: try await tar.checked(["-tf", archive]), as: UTF8.self).split(separator: "\n")
    #expect(
        Set(entries.map(String.init))
            == Set(["oci-layout", "index.json", "blobs/", "blobs/sha256/"] + saved.map { "blobs/sha256/" + $0 }))
    // The archive may be shared, so it does not name the user who saved it.
    let listing = String(decoding: try await tar.checked(["-tvf", archive]), as: UTF8.self)
    #expect(!listing.contains(NSUserName()))

    let refused = directory + "/refused.tar"
    let error = await #expect(throws: APIError.self) {
        try await archiveStoredImages([(names[0], try root(empty))], from: store, to: refused)
    }
    #expect(error?.status == 404 && error?.message.contains(names[0]) == true)
    #expect(
        try FileManager.default.contentsOfDirectory(atPath: directory).sorted() == ["content", "images.tar", "output"])
}

/// Saves, removes and reloads an image whose index lists a platform that is not stored.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativePartialImageSaveRoundTrip() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: try await NativeRuntime())
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let tar = ProcessRunner(binary: "/usr/bin/tar")
    let marker = newID()
    let name = "localhost/dockair-test/partial-" + String(marker.prefix(10)) + ":one"
    func run(_ args: [String]) async throws -> String {
        String(decoding: try await docker.checked(args, timeout: .seconds(60)), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func check() async throws {
        let blobs = directory + "/layout/blobs/sha256"
        try FileManager.default.createDirectory(atPath: blobs, withIntermediateDirectories: true)
        try Data(marker.utf8).write(to: URL(fileURLWithPath: directory + "/marker"))
        let layer = try await tar.checked(["-cf", "-", "-C", directory, "marker"])
        let arm = try writePlatform("arm64", layer: layer, blobs: blobs)
        var root = try writeIndex([absentPlatform("amd64"), arm], blobs: blobs)
        root["annotations"] = ["io.containerd.image.name": .string(name)]
        try JSON.object(["imageLayoutVersion": "1.0.0"]).data()
            .write(to: URL(fileURLWithPath: directory + "/layout/oci-layout"))
        try JSON.object(["schemaVersion": 2, "manifests": [root]]).data()
            .write(to: URL(fileURLWithPath: directory + "/layout/index.json"))
        _ = try await tar.checked(["-cf", directory + "/built.tar", "-C", directory + "/layout", "."])

        _ = try await run(["load", "--quiet", "--input", directory + "/built.tar"])
        _ = try await run(["save", "--output", directory + "/saved.tar", name])
        _ = try await run(["rmi", name])
        await #expect(throws: CommandError.self) { try await run(["image", "inspect", name]) }
        _ = try await run(["load", "--quiet", "--input", directory + "/saved.tar"])
        #expect(try await run(["image", "inspect", "--format", "{{.Id}}", name]) == root["digest"].string)
        // The layer came back too.
        let container = try await run(["create", "--network", "none", name, "/marker"])
        _ = try await run(["cp", container + ":/marker", directory + "/copied"])
        _ = try await run(["rm", container])
        #expect(try String(contentsOfFile: directory + "/copied", encoding: .utf8) == marker)
    }
    let result: Result<Void, any Error>
    do { result = .success(try await check()) } catch { result = .failure(error) }
    _ = try? await docker.run(["rmi", "--force", name], timeout: .seconds(30))
    await server.stop()
    try result.get()
}

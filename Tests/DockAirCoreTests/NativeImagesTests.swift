import ContainerAPIClient
import ContainerPersistence
import ContainerResource
import ContainerizationOCI
import Foundation
import Testing

@testable import DockAirCore

private func image(_ reference: String, _ digit: Character, annotated name: String? = nil) -> ClientImage {
    var descriptor = Descriptor(
        mediaType: MediaTypes.index, digest: "sha256:" + String(repeating: digit, count: 64), size: 1)
    if let name { descriptor.annotations = ["com.apple.containerization.image.name": name] }
    return ClientImage(description: ImageDescription(reference: reference, descriptor: descriptor))
}

/// `docker tag` copies the annotation that `docker load` left, so it can name another image by now.
@Test func storedImageIgnoresNamesLeftByAnArchive() throws {
    let config = ContainerSystemConfig()
    let one = "ghcr.io/lab/app:one"
    let images = [
        image("ghcr.io/lab/app:two", "2", annotated: one), image(one, "1"),
        image("docker.io/library/alpine:latest", "3"),
        image("sha256:" + String(repeating: "4", count: 64), "4"),
    ]
    #expect(try storedImage(one, in: images, config: config).digest.hasSuffix("1"))
    #expect(try storedImage("ghcr.io/lab/app:two", in: images, config: config).digest.hasSuffix("2"))
    #expect(try storedImage("alpine", in: images, config: config).digest.hasSuffix("3"))
    #expect(try storedImage(images[3].reference, in: images, config: config).digest.hasSuffix("4"))
    // An archive can name its image without a registry. The full name wins if both exist.
    let short = image("app:latest", "5")
    let full = image("docker.io/library/app:latest", "6")
    #expect(try storedImage("app", in: [short], config: config).digest.hasSuffix("5"))
    #expect(try storedImage("app:latest", in: [short, full], config: config).digest.hasSuffix("6"))
    // An old name is not a name: Docker answers "No such image" after `docker rmi`.
    let error = #expect(throws: APIError.self) {
        try storedImage(one, in: [images[0]], config: config)
    }
    #expect(error?.status == 404)
}

/// Load an image, tag it, then reuse its first name for another one. Runs no container.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeReusedImageNamesStayExact() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    try await ensureNativeImage(runtime, "alpine:3.22")
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let tar = ProcessRunner(binary: "/usr/bin/tar")
    // Only a name with a registry matches the annotation. Nothing is pushed or pulled.
    let base = "localhost/dockair-test/exact-" + String(newID().prefix(10))
    let (one, two, three) = (base + ":one", base + ":two", base + ":three")
    func run(_ args: [String]) async throws -> String {
        String(decoding: try await docker.checked(args, timeout: .seconds(60)), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func id(_ name: String) async throws -> String { try await run(["image", "inspect", "--format", "{{.Id}}", name]) }
    func check() async throws {
        try Data("marker".utf8).write(to: URL(fileURLWithPath: directory + "/marker"))
        _ = try await tar.checked(["-cf", directory + "/root.tar", "-C", directory, "marker"])
        _ = try await run(["import", directory + "/root.tar", one])
        _ = try await run(["save", "--output", directory + "/saved.tar", one])
        _ = try await run(["rmi", one])
        _ = try await run(["load", "--quiet", "--input", directory + "/saved.tar"])
        let imported = try await id(one)
        _ = try await run(["tag", one, two])
        _ = try await run(["rmi", one])
        await #expect(throws: CommandError.self) { try await id(one) }
        _ = try await run(["tag", "alpine:3.22", one])
        let alpine = try await id("alpine:3.22")
        #expect(try await id(two) == imported)
        #expect(try await id(one) == alpine && alpine != imported)
        _ = try await run(["save", "--output", directory + "/reused.tar", one])
        let index = try JSON.decode(try await tar.checked(["-xOf", directory + "/reused.tar", "index.json"]))
        #expect(index["manifests"].array.map { $0["digest"].string } == [alpine])
        // Apple resolves the name of a new container itself, still to the imported image.
        let refused = try await docker.run(["create", "--network", "none", one, "true"], timeout: .seconds(60))
        #expect(refused.code != 0)
        #expect(
            String(decoding: refused.stderr, as: UTF8.self).contains("resolves \(one) to a different image, \(two)"))
        #expect(try await run(["ps", "--all", "--quiet"]).isEmpty)
        _ = try await run(["tag", one, three])
        let created = try await run(["create", "--network", "none", three, "true"])
        #expect(try await run(["inspect", "--format", "{{.Image}}", created]) == alpine)
        _ = try await run(["rm", created])
    }
    let result: Result<Void, any Error>
    do { result = .success(try await check()) } catch { result = .failure(error) }
    for name in [one, two, three] { _ = try? await docker.run(["rmi", name], timeout: .seconds(30)) }
    await server.stop()
    try result.get()
}

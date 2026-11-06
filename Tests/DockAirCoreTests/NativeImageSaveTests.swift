import Foundation
import Testing

@testable import DockAirCore

/// Read-only native smoke: explicitly select an already-cached image. Unlike
/// the general native matrix, this test never pulls or loads an image or VM.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_SAVE_IMAGE"] != nil))
func nativeDockerImageSave() async throws {
    let reference = try #require(ProcessInfo.processInfo.environment["DOCKAIR_TEST_SAVE_IMAGE"])
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    do {
        let archive = directory + "/image.tar"
        let saved = try await ProcessRunner(binary: executablePath("docker"), environment: environment).run(
            ["image", "save", "-o", archive, reference], timeout: .seconds(330))
        #expect(saved.code == 0, "\(String(decoding: saved.stderr, as: UTF8.self))")
        let tar = ProcessRunner(binary: "/usr/bin/tar")
        let layout = try await tar.run(["-xOf", archive, "oci-layout"], timeout: .seconds(30))
        #expect(layout.code == 0, "\(String(decoding: layout.stderr, as: UTF8.self))")
        #expect(try JSON.decode(layout.stdout)["imageLayoutVersion"].string == "1.0.0")
        let index = try await tar.run(["-xOf", archive, "index.json"], timeout: .seconds(30))
        #expect(index.code == 0, "\(String(decoding: index.stderr, as: UTF8.self))")
        #expect(try !JSON.decode(index.stdout)["manifests"].array.isEmpty)
        try await eventually {
            ((try? FileManager.default.contentsOfDirectory(atPath: directory + "/state")) ?? []).allSatisfy {
                !$0.hasPrefix("archive-")
            }
        }
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

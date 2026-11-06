import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("node")) != nil && (try? executablePath("docker")) != nil))
func imageSaveDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = await saveFixtureRuntime()
    let alpine = "docker.io/library/alpine:3.22"
    let latest = "docker.io/library/alpine:latest"
    let alpineDigest = "docker.io/library/alpine@sha256:" + String(repeating: "2", count: 64)
    let nginx = "docker.io/library/nginx:1.27"
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let out = directory + "/out"
    try privateDirectory(out)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    // Selectors the fixture script feeds to the CLI: tag, bare repository,
    // fully qualified spelling, image ID prefix and a missing reference.
    let selectors = ["alpine:3.22", "alpine", "docker.io/library/alpine:3.22", "aaaaaaaaaaaa", "nope:latest"]
    do {
        let result = try await ProcessRunner(binary: executablePath("node"), environment: environment).run(
            [root + "/scripts/tests/fixtures/image-save-client.mjs", server.socket, out] + selectors + [
                try executablePath("docker")
            ], timeout: .seconds(60))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("image-save-client-ok"))
        // Tag, repository expansion, encoded spelling, image ID and the
        // deduplicated multi-selection save.
        #expect(
            await runtime.savedImageReferences
                == [[alpine], [alpine, latest, alpineDigest], [alpine], [nginx], [alpine, latest, alpineDigest]])
        let expected = await runtime.imageSaveArchive
        for archive in ["tag", "repo", "encoded", "id", "multi"] {
            #expect(try Data(contentsOf: URL(fileURLWithPath: out + "/" + archive + ".tar")) == expected)
        }
        // A native failure surfaces through the CLI without streaming an archive.
        await runtime.setImageSaveFailure()
        let failed = try await docker.run(["save", "-o", out + "/failure.tar", "alpine:3.22"])
        #expect(failed.code != 0)
        #expect(String(decoding: failed.stdout + failed.stderr, as: UTF8.self).contains("fixture image save failure"))
        #expect(await runtime.savedImageReferences.count == 6)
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

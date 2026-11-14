import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("node")) != nil && (try? executablePath("docker")) != nil))
func legacyLoadDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let shared = legacyLayer("client")
    let own = legacyLayer("client-b")
    // Written from files built here, never by a Docker daemon.
    let archives: [(String, Data)] = [
        (
            "classic.tar",
            try legacyClassicArchive([
                LegacyImage(tags: ["example.com/legacy:v1", "example.com/legacy:stable"], layers: [shared]),
                LegacyImage(tags: ["example.com/legacy-b:v1"], layers: [shared, own]),
            ])
        ),
        ("untagged.tar", try legacyClassicArchive([LegacyImage(tags: [], layers: [own])])),
        (
            "escaping.tar",
            rootfsTar([
                rootfsTarEntry("config.json", content: try legacyConfig(layers: [shared])),
                rootfsTarEntry("layer.tar", type: 50, link: "../../outside"),
                rootfsTarEntry(
                    "manifest.json",
                    content: Data(#"[{"Config":"config.json","RepoTags":["x:1"],"Layers":["layer.tar"]}]"#.utf8)),
            ])
        ),
        (
            "mismatched.tar",
            rootfsTar([
                rootfsTarEntry("config.json", content: try legacyConfig(layers: [own])),
                rootfsTarEntry("layer.tar", content: shared),
                rootfsTarEntry(
                    "manifest.json",
                    content: Data(#"[{"Config":"config.json","RepoTags":["x:1"],"Layers":["layer.tar"]}]"#.utf8)),
            ])
        ),
    ]
    for (name, data) in archives { try data.write(to: URL(fileURLWithPath: directory + "/" + name)) }

    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    do {
        let result = try await ProcessRunner(binary: executablePath("node"), environment: environment).run(
            [
                root + "/scripts/tests/fixtures/legacy-load-client.mjs", server.socket, try executablePath("docker"),
                directory + "/classic.tar", directory + "/untagged.tar", directory + "/escaping.tar",
                directory + "/mismatched.tar",
            ], timeout: .seconds(90))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("legacy-load-client-ok"))
        // Plain, quiet, stdin and untagged loads reach the loader; both rejections stop before it.
        let loaded = await runtime.loadedImageArchives
        try #require(loaded.count == 4)

        let unpacked = directory + "/layout"
        try FileManager.default.createDirectory(atPath: unpacked, withIntermediateDirectories: true)
        try loaded[0].write(to: URL(fileURLWithPath: unpacked + ".tar"))
        _ = try await ProcessRunner(binary: "/usr/bin/tar").checked(
            ["-xf", unpacked + ".tar", "-C", unpacked], timeout: .seconds(10))
        func blob(_ digest: String) throws -> Data {
            try Data(contentsOf: URL(fileURLWithPath: unpacked + "/blobs/sha256/" + digest.dropFirst(7)))
        }
        let index = try JSON.decode(Data(contentsOf: URL(fileURLWithPath: unpacked + "/index.json")))
        #expect(
            index["manifests"].array.map { $0["annotations"]["io.containerd.image.name"].string } == [
                "example.com/legacy:v1", "example.com/legacy:stable", "example.com/legacy-b:v1",
            ])
        let second = try JSON.decode(blob(index["manifests"].array[2]["digest"].string))
        #expect(second["layers"].array.map { $0["digest"].string } == [legacySha256(shared), legacySha256(own)])
        #expect(try blob(legacySha256(shared)) == shared)
        await gateway.closeStreams()
        await server.stop()
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: directory + "/state").allSatisfy {
                !$0.hasPrefix("archive-")
            })
    } catch {
        await gateway.closeStreams()
        await server.stop()
        throw error
    }
}

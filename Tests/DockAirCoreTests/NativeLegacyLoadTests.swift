import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeDockerLoadClassicArchive() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    // The cached image only: this test never pulls.
    _ = try await runtime.image("alpine:3.22")
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let suffix = String(newID().prefix(10))
    let tags = ["dockair-test/legacy-" + suffix + ":v1", "dockair-test/legacy-" + suffix + ":v2"]
    let containers = ["dockair-legacy-" + suffix, "dockair-legacy-" + suffix + "-second"]
    func output(_ result: CommandResult) -> String { String(decoding: result.stdout, as: UTF8.self) }
    func cleanup() async {
        for name in containers { _ = try? await docker.run(["rm", "-f", name], timeout: .seconds(30)) }
        for tag in tags { _ = try? await docker.run(["rmi", tag], timeout: .seconds(30)) }
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
    }
    do {
        // Rewrite the OCI layout `docker save` produces into the classic format.
        let saved = directory + "/saved.tar"
        let save = try await docker.run(["save", "--output", saved, "alpine:3.22"], timeout: .seconds(120))
        #expect(save.code == 0, "\(String(decoding: save.stderr, as: UTF8.self))")
        let oci = directory + "/oci"
        try FileManager.default.createDirectory(atPath: oci, withIntermediateDirectories: true)
        _ = try await ProcessRunner(binary: "/usr/bin/tar").checked(["-xf", saved, "-C", oci], timeout: .seconds(60))
        func blob(_ digest: String) throws -> Data {
            try Data(contentsOf: URL(fileURLWithPath: oci + "/blobs/sha256/" + digest.dropFirst(7)))
        }
        let index = try JSON.decode(Data(contentsOf: URL(fileURLWithPath: oci + "/index.json")))
        var manifest = try JSON.decode(blob(try #require(index["manifests"].array.first)["digest"].string))
        if case .array(let platforms) = manifest["manifests"] {
            let arm = try #require(
                platforms.first {
                    $0["platform"]["os"] == "linux" && $0["platform"]["architecture"] == "arm64"
                })
            manifest = try JSON.decode(blob(arm["digest"].string))
        }
        let configData = try blob(manifest["config"]["digest"].string)
        let diffIDs = try JSON.decode(configData)["rootfs"]["diff_ids"].strings
        var entries = [rootfsTarEntry("alpine-config.json", content: configData)]
        var layerNames: [String] = []
        for (position, layer) in manifest["layers"].array.enumerated() {
            var data = try blob(layer["digest"].string)
            // A classic archive stores the plain tar; the OCI layer may be gzip.
            if data.starts(with: [0x1f, 0x8b]) { data = try gunzip(data, limit: maxBuildBytes) }
            #expect(legacySha256(data) == diffIDs[position])
            layerNames.append("layer\(position)/layer.tar")
            entries.append(rootfsTarEntry(layerNames[position], content: data))
        }
        let classic: JSON = [
            ["Config": "alpine-config.json", "RepoTags": .strings(tags), "Layers": .strings(layerNames)]
        ]
        entries.append(rootfsTarEntry("manifest.json", content: try classic.data()))
        let archive = directory + "/classic.tar"
        try rootfsTar(entries).write(to: URL(fileURLWithPath: archive))

        let load = try await docker.run(["load", "--input", archive], timeout: .seconds(180))
        #expect(load.code == 0, "\(String(decoding: load.stderr, as: UTF8.self))")
        for tag in tags { #expect(output(load).contains("Loaded image: " + tag + "\n"), "\(output(load))") }

        // Both tags name one image, and a container runs from it.
        let identifiers = try await docker.run(
            ["image", "inspect", "--format", "{{.Id}} {{.Os}}/{{.Architecture}}", tags[0], tags[1]],
            timeout: .seconds(30))
        let lines = output(identifiers).split(separator: "\n").map(String.init)
        try #require(lines.count == 2, "\(output(identifiers))")
        #expect(lines[0] == lines[1])
        #expect(lines[0].hasSuffix(" linux/arm64"), "\(lines[0])")
        let run = try await docker.run(
            ["run", "--name", containers[0], "--network", "none", tags[0], "cat", "/etc/alpine-release"],
            timeout: .seconds(60))
        #expect(output(run).hasPrefix("3.22"), "\(output(run)) \(String(decoding: run.stderr, as: UTF8.self))")
        let second = try await docker.run(
            ["run", "--name", containers[1], "--network", "none", tags[1], "echo", "second"], timeout: .seconds(60))
        #expect(output(second) == "second\n", "\(String(decoding: second.stderr, as: UTF8.self))")
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}

import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("bun")) != nil && (try? executablePath("docker")) != nil))
func importDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let tarball = directory + "/rootfs.tar"
    let gzipped = directory + "/rootfs.tar.gz"
    let rootfs = rootfsTar([
        rootfsTarEntry("etc/", type: 53, mode: 0o755),
        rootfsTarEntry("etc/alpine-release", content: Data("3.22.0\n".utf8)),
        rootfsTarEntry("etc/release", type: 50, link: "alpine-release"),
    ])
    try rootfs.write(to: URL(fileURLWithPath: tarball))
    _ = try await ProcessRunner(binary: "/bin/sh").checked([
        "-c", "/usr/bin/gzip -c \"$1\" > \"$2\"", "sh", tarball, gzipped,
    ])
    await runtime.setImageLoadReferences(["example.com/imported:v1"])

    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    do {
        let result = try await ProcessRunner(binary: executablePath("bun"), environment: environment).run(
            [
                root + "/scripts/tests/fixtures/import-client.ts", server.socket, try executablePath("docker"),
                tarball, gzipped,
            ], timeout: .seconds(90))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("import-client-ok"))
        // Tagged, streamed, gzip and platform imports reach the loader; every failure stops before it.
        let archives = await runtime.loadedImageArchives
        try #require(archives.count == 4)

        func unpack(_ index: Int) async throws -> (index: JSON, config: JSON, layer: Data) {
            let unpacked = directory + "/layout-\(index)"
            try FileManager.default.createDirectory(atPath: unpacked, withIntermediateDirectories: true)
            try archives[index].write(to: URL(fileURLWithPath: unpacked + ".tar"))
            _ = try await ProcessRunner(binary: "/usr/bin/tar").checked(
                ["-xf", unpacked + ".tar", "-C", unpacked], timeout: .seconds(10))
            func blob(_ digest: String) throws -> Data {
                try Data(contentsOf: URL(fileURLWithPath: unpacked + "/blobs/sha256/" + digest.dropFirst(7)))
            }
            let index = try JSON.decode(Data(contentsOf: URL(fileURLWithPath: unpacked + "/index.json")))
            let manifest = try JSON.decode(blob(index["manifests"].array[0]["digest"].string))
            return (
                index, try JSON.decode(blob(manifest["config"]["digest"].string)),
                try blob(manifest["layers"].array[0]["digest"].string)
            )
        }
        let (index, config, layer) = try await unpack(0)
        // The CLI sends the whole reference as `repo` and leaves `tag` empty.
        #expect(
            index["manifests"].array[0]["annotations"]["org.opencontainers.image.ref.name"] == "example.com/imported:v1"
        )
        #expect(config["config"] == ["Cmd": ["serve"], "Env": ["MODE=prod"], "ExposedPorts": ["8080/tcp": [:]]])
        #expect(config["history"].array[0]["comment"] == "snapshot")
        let listing = directory + "/layer.tar"
        try layer.write(to: URL(fileURLWithPath: listing))
        let names = String(
            decoding: try await ProcessRunner(binary: "/usr/bin/tar").checked(["-tf", listing]), as: UTF8.self)
        #expect(names.split(separator: "\n").map(String.init) == ["etc/", "etc/alpine-release", "etc/release"])

        let streamed = try await unpack(1)
        #expect(
            streamed.index["manifests"].array[0]["annotations"]["org.opencontainers.image.ref.name"]
                == "example.com/streamed:v1")
        #expect(streamed.config["history"].array[0]["comment"] == "Imported from -")
        let untagged = try await unpack(2)
        let name = untagged.index["manifests"].array[0]["annotations"]["org.opencontainers.image.ref.name"].string
        #expect(name.hasPrefix(untaggedCommitRepository + "@sha256:"))
        // Plain, streamed and gzip uploads of one filesystem produce one layer.
        #expect(Set([layer, streamed.layer, untagged.layer]).count == 1)
        let amd = try await unpack(3)
        #expect(amd.config["architecture"] == "amd64")
        await gateway.closeStreams()
        await server.stop()
    } catch {
        await gateway.closeStreams()
        await server.stop()
        throw error
    }
}

extension FixtureRuntime {
    fileprivate func setImageLoadReferences(_ references: [String]) { imageLoadReferences = references }
}

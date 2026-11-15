import Foundation
import Testing

@testable import DockAirCore

private struct NativeLegacyEnvironment {
    let directory: String
    let runtime: NativeRuntime
    let store: Store
    let gateway: Gateway
    let server: GatewayServer
    let docker: ProcessRunner
    var tags: [String] = []
    var containers: [String] = []

    static func start() async throws -> NativeLegacyEnvironment {
        let directory = try temporaryDirectory()
        let runtime = try await NativeRuntime()
        // The cached image only: these tests never pull.
        _ = try await runtime.image("alpine:3.22")
        let store = try Store(directory: directory + "/state")
        let gateway = Gateway(store: store, runtime: runtime)
        let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
        environment["DOCKER_HOST"] = "unix://" + server.socket
        environment["DOCKER_CONFIG"] = directory + "/docker-config"
        try privateDirectory(environment["DOCKER_CONFIG"]!)
        return NativeLegacyEnvironment(
            directory: directory, runtime: runtime, store: store, gateway: gateway, server: server,
            docker: ProcessRunner(binary: try executablePath("docker"), environment: environment))
    }

    /// Removes only the tags and containers this test named, then the test directory.
    func cleanup() async {
        for name in containers { _ = try? await docker.run(["rm", "-f", name], timeout: .seconds(30)) }
        for tag in tags { _ = try? await docker.run(["rmi", tag], timeout: .seconds(30)) }
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
        try? FileManager.default.removeItem(atPath: directory)
    }

    /// The config and plain layer tars of the cached `alpine:3.22`, read from the
    /// OCI layout that `docker save` produces through the gateway.
    func alpine() async throws -> (config: Data, layers: [Data]) {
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
        let config = try blob(manifest["config"]["digest"].string)
        let diffIDs = try JSON.decode(config)["rootfs"]["diff_ids"].strings
        var layers: [Data] = []
        for (position, layer) in manifest["layers"].array.enumerated() {
            var data = try blob(layer["digest"].string)
            // A classic archive stores the plain tar; the OCI layer may be gzip.
            if data.starts(with: [0x1f, 0x8b]) { data = try gunzip(data, limit: maxBuildBytes) }
            #expect(legacySha256(data) == diffIDs[position])
            layers.append(data)
        }
        return (config, layers)
    }

    func output(_ result: CommandResult) -> String { String(decoding: result.stdout, as: UTF8.self) }
    func errors(_ result: CommandResult) -> String { String(decoding: result.stderr, as: UTF8.self) }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeDockerLoadClassicArchive() async throws {
    var n = try await NativeLegacyEnvironment.start()
    let suffix = String(newID().prefix(10))
    n.tags = ["dockair-test/legacy-" + suffix + ":v1", "dockair-test/legacy-" + suffix + ":v2"]
    n.containers = ["dockair-legacy-" + suffix, "dockair-legacy-" + suffix + "-second"]
    do {
        let alpine = try await n.alpine()
        // Rewrite the OCI layout into the classic format: one image, two tags.
        var entries = [rootfsTarEntry("alpine-config.json", content: alpine.config)]
        var layerNames: [String] = []
        for (position, layer) in alpine.layers.enumerated() {
            layerNames.append("layer\(position)/layer.tar")
            entries.append(rootfsTarEntry(layerNames[position], content: layer))
        }
        let classic: JSON = [
            ["Config": "alpine-config.json", "RepoTags": .strings(n.tags), "Layers": .strings(layerNames)]
        ]
        entries.append(rootfsTarEntry("manifest.json", content: try classic.data()))
        let archive = n.directory + "/classic.tar"
        try rootfsTar(entries).write(to: URL(fileURLWithPath: archive))

        let load = try await n.docker.run(["load", "--input", archive], timeout: .seconds(180))
        #expect(load.code == 0, "\(n.errors(load))")
        for tag in n.tags { #expect(n.output(load).contains("Loaded image: " + tag + "\n"), "\(n.output(load))") }

        // Both tags name one image, and containers run from it.
        let identifiers = try await n.docker.run(
            ["image", "inspect", "--format", "{{.Id}} {{.Os}}/{{.Architecture}}", n.tags[0], n.tags[1]],
            timeout: .seconds(30))
        let lines = n.output(identifiers).split(separator: "\n").map(String.init)
        try #require(lines.count == 2, "\(n.output(identifiers))")
        #expect(lines[0] == lines[1])
        #expect(lines[0].hasSuffix(" linux/arm64"), "\(lines[0])")
        let run = try await n.docker.run(
            ["run", "--name", n.containers[0], "--network", "none", n.tags[0], "cat", "/etc/alpine-release"],
            timeout: .seconds(60))
        #expect(n.output(run).hasPrefix("3.22"), "\(n.output(run)) \(n.errors(run))")
        let second = try await n.docker.run(
            ["run", "--name", n.containers[1], "--network", "none", n.tags[1], "echo", "second"],
            timeout: .seconds(60))
        #expect(n.output(second) == "second\n", "\(n.errors(second))")
        await n.cleanup()
    } catch {
        await n.cleanup()
        throw error
    }
}

/// Two images that share one layer, in one archive. The first reuses the cached
/// config of `alpine:3.22`, so a blob Apple's store already holds is named by its
/// index; the second differs only in `Env`, and its layer is a symlink to the
/// first's, as Docker 24 wrote duplicates. Apple's loader fails when one load
/// names a stored blob twice, so each image must go in its own native load.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeDockerLoadClassicImagesSharingAStoredLayer() async throws {
    var n = try await NativeLegacyEnvironment.start()
    let suffix = String(newID().prefix(10))
    n.tags = ["dockair-test/legacy-a-" + suffix + ":v1", "dockair-test/legacy-b-" + suffix + ":v1"]
    n.containers = ["dockair-legacy-a-" + suffix, "dockair-legacy-b-" + suffix]
    do {
        let alpine = try await n.alpine()
        var variant = try JSON.decode(alpine.config)
        variant["config"]["Env"] = .array(variant["config"]["Env"].array + [.string("LEGACY_VARIANT=b")])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let variantConfig = try encoder.encode(variant)
        #expect(legacySha256(variantConfig) != legacySha256(alpine.config))

        var entries = [
            rootfsTarEntry("a-config.json", content: alpine.config),
            rootfsTarEntry("b-config.json", content: variantConfig),
        ]
        var firstLayers: [String] = []
        var secondLayers: [String] = []
        for (position, layer) in alpine.layers.enumerated() {
            firstLayers.append("a\(position)/layer.tar")
            secondLayers.append("b\(position)/layer.tar")
            entries.append(rootfsTarEntry(firstLayers[position], content: layer))
            entries.append(rootfsTarEntry(secondLayers[position], type: 50, link: "../" + firstLayers[position]))
        }
        let classic: JSON = [
            ["Config": "a-config.json", "RepoTags": [.string(n.tags[0])], "Layers": .strings(firstLayers)],
            ["Config": "b-config.json", "RepoTags": [.string(n.tags[1])], "Layers": .strings(secondLayers)],
        ]
        entries.append(rootfsTarEntry("manifest.json", content: try classic.data()))
        let archive = n.directory + "/two-images.tar"
        try rootfsTar(entries).write(to: URL(fileURLWithPath: archive))

        let load = try await n.docker.run(["load", "--input", archive], timeout: .seconds(180))
        #expect(load.code == 0, "\(n.errors(load))")
        for tag in n.tags { #expect(n.output(load).contains("Loaded image: " + tag + "\n"), "\(n.output(load))") }

        let first = try await n.docker.run(
            [
                "run", "--name", n.containers[0], "--network", "none", n.tags[0], "sh", "-c",
                "echo \"[$LEGACY_VARIANT]\"",
            ],
            timeout: .seconds(60))
        #expect(n.output(first) == "[]\n", "\(n.output(first)) \(n.errors(first))")
        let second = try await n.docker.run(
            [
                "run", "--name", n.containers[1], "--network", "none", n.tags[1], "sh", "-c",
                "echo \"$LEGACY_VARIANT\"; cat /etc/alpine-release",
            ], timeout: .seconds(60))
        #expect(n.output(second).hasPrefix("b\n3.22"), "\(n.output(second)) \(n.errors(second))")
        await n.cleanup()
    } catch {
        await n.cleanup()
        throw error
    }
}

/// `docker save` of two tags of one stored image and of a second image sharing
/// its layer writes three index descriptors, two naming the same manifest, as
/// Docker 25 and later do. One native load of that index fails on the stored
/// blobs, so DockAir loads each distinct manifest on its own and tags the rest.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeDockerLoadOCIArchiveWithSeveralTagsOfStoredImages() async throws {
    var n = try await NativeLegacyEnvironment.start()
    let suffix = String(newID().prefix(10))
    let first = ["dockair-test/split-" + suffix + ":v1", "dockair-test/split-" + suffix + ":v2"]
    let variantTag = "dockair-test/split-b-" + suffix + ":v1"
    n.tags = first + [variantTag]
    n.containers = ["dockair-split-" + suffix, "dockair-split-b-" + suffix]
    do {
        for tag in first {
            let tagged = try await n.docker.run(["tag", "alpine:3.22", tag], timeout: .seconds(30))
            #expect(tagged.code == 0, "\(n.errors(tagged))")
        }
        // The second image: alpine's layers under a config that differs only in `Env`.
        let alpine = try await n.alpine()
        var variant = try JSON.decode(alpine.config)
        variant["config"]["Env"] = .array(variant["config"]["Env"].array + [.string("SPLIT_VARIANT=b")])
        var entries = [rootfsTarEntry("config.json", content: try variant.data())]
        var layerNames: [String] = []
        for (position, layer) in alpine.layers.enumerated() {
            layerNames.append("layer\(position)/layer.tar")
            entries.append(rootfsTarEntry(layerNames[position], content: layer))
        }
        let classic: JSON = [
            ["Config": "config.json", "RepoTags": [.string(variantTag)], "Layers": .strings(layerNames)]
        ]
        entries.append(rootfsTarEntry("manifest.json", content: try classic.data()))
        let classicArchive = n.directory + "/variant.tar"
        try rootfsTar(entries).write(to: URL(fileURLWithPath: classicArchive))
        let variantLoad = try await n.docker.run(["load", "--input", classicArchive], timeout: .seconds(180))
        #expect(variantLoad.code == 0, "\(n.errors(variantLoad))")

        let saved = n.directory + "/split.tar"
        let save = try await n.docker.run(["save", "--output", saved] + n.tags, timeout: .seconds(180))
        #expect(save.code == 0, "\(n.errors(save))")
        let index = try JSON.decode(
            try await ProcessRunner(binary: "/usr/bin/tar").checked(
                ["-xOf", saved, "index.json"], timeout: .seconds(60)))
        let digests = index["manifests"].array.map { $0["digest"].string }
        #expect(digests.count == 3 && Set(digests).count == 2, "\(digests)")

        // Every name is still in the store, so every blob the archive names is too.
        let load = try await n.docker.run(["load", "--input", saved], timeout: .seconds(180))
        #expect(load.code == 0, "\(n.output(load)) \(n.errors(load))")
        for tag in n.tags { #expect(n.output(load).contains("/" + tag + "\n"), "\(n.output(load))") }

        let run = try await n.docker.run(
            ["run", "--name", n.containers[0], "--network", "none", first[1], "cat", "/etc/alpine-release"],
            timeout: .seconds(60))
        #expect(n.output(run).hasPrefix("3.22"), "\(n.output(run)) \(n.errors(run))")
        let second = try await n.docker.run(
            ["run", "--name", n.containers[1], "--network", "none", variantTag, "sh", "-c", "echo \"$SPLIT_VARIANT\""],
            timeout: .seconds(60))
        #expect(n.output(second) == "b\n", "\(n.output(second)) \(n.errors(second))")
        await n.cleanup()
    } catch {
        await n.cleanup()
        throw error
    }
}

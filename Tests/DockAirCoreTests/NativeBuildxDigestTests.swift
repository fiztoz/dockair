import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILDX_DIGEST"] == "1"))
func nativeDockerBuildxDigestOnlyBaseAndTarExport() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let context = directory + "/context"
    try privateDirectory(context)
    let runtime = try await NativeRuntime()
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    let token = newID()
    // The fresh repository exists only as a local store key. The builder VM cannot
    // resolve or download these randomly generated layers from its own loopback port 1.
    let repository = "127.0.0.1:1/dockair-" + token
    let seed = repository + ":seed"
    let dockerConfig = directory + "/docker-config"
    let first = Data(("inherited-" + token).utf8)
    let second = Data(("replaced-" + token).utf8)
    let layers = [
        rootfsTar([
            rootfsTarEntry("inherited", content: first), rootfsTarEntry("replaced", content: Data("old".utf8)),
        ]),
        rootfsTar([rootfsTarEntry("replaced", content: second)]),
    ]
    func cleanup() async throws {
        await server.stop()
        for row in try await runtime.images() {
            let key = row["buildReference"].string
            if imageRepository(key) == repository { try await runtime.untagImage(key) }
        }
        try #require(
            try await runtime.images().allSatisfy { imageRepository($0["buildReference"].string) != repository })
    }
    do {
        try privateDirectory(dockerConfig + "/cli-plugins")
        try FileManager.default.createSymbolicLink(
            atPath: dockerConfig + "/cli-plugins/docker-buildx",
            withDestinationPath: try executablePath("docker-buildx"))
        var env = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("BUILDX_") && !$0.key.hasPrefix("BUILDKIT_")
        }
        env["DOCKER_CONFIG"] = dockerConfig
        env["DOCKER_HOST"] = "unix://" + server.socket
        let docker = ProcessRunner(binary: try executablePath("docker"), environment: env)
        let archive = directory + "/seed.tar"
        let base = try legacyClassicArchive([LegacyImage(tags: [seed], layers: layers)])
        try base.write(to: URL(fileURLWithPath: archive))
        _ = try await docker.checked(["load", "--input", archive])
        let descriptor = try await runtime.image(seed)["configuration"]["descriptor"]
        let pinned = repository + "@" + descriptor["digest"].string
        try #require(validBuildKitDescriptor(descriptor))
        try await runtime.tag(seed, target: pinned)
        try await runtime.untagImage(seed)
        let keys = try await runtime.images().map { $0["buildReference"].string }.filter {
            imageRepository($0) == repository
        }
        try #require(keys == [pinned])
        let driver = try await docker.checked(["buildx", "inspect", "default", "--bootstrap"], timeout: .seconds(150))
        try #require(
            String(decoding: driver, as: UTF8.self).split(separator: "\n").contains {
                $0.split(whereSeparator: \.isWhitespace) == ["Driver:", "docker"]
            })
        let extra = Data(("context-" + token).utf8)
        try extra.write(to: URL(fileURLWithPath: context + "/context-file"))
        try Data("FROM \(pinned)\nCOPY context-file /context-file\n".utf8)
            .write(to: URL(fileURLWithPath: context + "/Dockerfile"))
        let args = [
            "buildx", "build", "--builder", "default", "--platform", "linux/arm64", "--no-cache",
            "--provenance=false", "--progress", "plain",
        ]
        // Force remote resolution before the successful solve has had a chance
        // to populate the worker's source cache.
        let pull = try await docker.run(
            args + ["--pull", "--output", "type=cacheonly", context], timeout: .seconds(60))
        let rejected = String(decoding: pull.stdout + pull.stderr, as: UTF8.self)
        try #require(
            pull.code != 0 && rejected.contains(repository) && rejected.contains("connection refused"), "\(rejected)")
        let output = directory + "/rootfs.tar"
        _ = try await docker.checked(args + ["--output", "type=tar,dest=" + output, context], timeout: .seconds(120))
        let tar = ProcessRunner(binary: "/usr/bin/tar")
        let names = try await tar.checked(["-tf", output])
        try #require(
            Set(String(decoding: names, as: UTF8.self).split(separator: "\n")) == [
                "inherited", "replaced", "context-file",
            ])
        for (name, expected) in [("inherited", first), ("replaced", second), ("context-file", extra)] {
            try #require(try await tar.checked(["-xOf", output, name]) == expected)
        }
        for fileType in ["tar", "local"] {
            let destination = directory + "/combined-" + fileType
            let metadata = directory + "/metadata-" + fileType + ".json"
            let tag = repository + ":combined-" + fileType
            let filesystem = ["--output", "type=" + fileType + ",dest=" + destination]
            let image = ["--output", "type=image"]
            let outputs = fileType == "tar" ? filesystem + image : image + filesystem
            _ = try await docker.checked(
                args + ["-t", tag, "--metadata-file", metadata] + outputs + [context], timeout: .seconds(120))
            let inspection = try JSON.decode(await docker.checked(["image", "inspect", tag]))
            let loaded = try #require(inspection.array.first)
            let receipt = try JSON.decode(Data(contentsOf: URL(fileURLWithPath: metadata)))
            try #require(receipt["containerimage.digest"].string == loaded["Id"].string)
            try #require(!loaded["Id"].string.isEmpty)
            let diffIDs = loaded["RootFS"]["Layers"].array.map(\.string)
            try #require(diffIDs.count == 3 && Array(diffIDs.prefix(2)) == layers.map(legacySha256))
            for (name, expected) in [("inherited", first), ("replaced", second), ("context-file", extra)] {
                let bytes =
                    fileType == "tar"
                    ? try await tar.checked(["-xOf", destination, name])
                    : try Data(contentsOf: URL(fileURLWithPath: destination + "/" + name))
                try #require(bytes == expected)
            }
        }
        print(
            "Docker-driver digest-only base verified: \(pinned); tar and local files match; both simultaneous image loads retained the base layers."
        )
    } catch {
        do { try await cleanup() } catch let failure { Issue.record("Digest build cleanup failed: \(failure)") }
        throw error
    }
    try await cleanup()
}

import Foundation
import Testing

@testable import DockAirCore

private func platformImage(_ name: String, _ platforms: [(String, String)]) -> JSON {
    [
        "configuration": ["name": .string(name), "descriptor": ["digest": .string("sha256:" + name)]],
        "variants": .array(
            platforms.map { os, architecture in
                [
                    "platform": ["os": .string(os), "architecture": .string(architecture)], "size": 1,
                    "config": ["config": ["Cmd": ["sh"]], "rootfs": ["type": "layers", "diff_ids": []]],
                ]
            }),
    ]
}

@Test func defaultPullPlatformPrefersTheHostThenRosetta() throws {
    #expect(try defaultPullPlatform(["linux/amd64", "linux/arm64", "windows/amd64"]) == "linux/arm64")
    #expect(try defaultPullPlatform(["linux/arm64/v8"]) == "linux/arm64")
    #expect(try defaultPullPlatform(["linux/amd64", "windows/amd64"]) == "linux/amd64")
    #expect(try defaultPullPlatform([]) == "")
    do {
        _ = try defaultPullPlatform(["linux/s390x", "linux/arm/v7"])
        Issue.record("expected no matching manifest")
    } catch let error as APIError {
        #expect(error.status == 404)
        #expect(error.message == "no matching manifest for linux/arm64/v8 in the manifest list entries")
    }
}

@Test func imageVariantFallsBackToAmd64OnlyWithoutARequestedPlatform() {
    let both = platformImage("both", [("linux", "amd64"), ("linux", "arm64")])
    let intel = platformImage("intel", [("linux", "amd64")])
    let arm32 = platformImage("arm32", [("linux", "arm")])
    #expect(imageVariant(both).map(variantPlatform) == "linux/arm64")
    #expect(imageVariant(both, platform: "linux/amd64").map(variantPlatform) == "linux/amd64")
    #expect(imageVariant(intel).map(variantPlatform) == "linux/amd64")
    #expect(imageVariant(intel, platform: "linux/arm64") == nil)
    #expect(imageVariant(arm32) == nil)
}

@Test func imageInspectReportsDockerRootFSLayersForTheRequestedVariant() throws {
    var image = platformImage("both", [("linux", "amd64"), ("linux", "arm64")])
    var variants = image["variants"].array
    variants[1]["config"]["rootfs"]["diff_ids"] = ["sha256:base", "sha256:child"]
    image["variants"] = .array(variants)
    #expect(try imageInspect(image, platform: "linux/amd64")["RootFS"] == ["Type": "layers", "Layers": []])
    #expect(
        try imageInspect(image, platform: "linux/arm64")["RootFS"] == [
            "Type": "layers", "Layers": ["sha256:base", "sha256:child"],
        ])
}

@Test func crossBuilt386ImageMetadataRemainsAvailableOnAnARM64Host() throws {
    var image = platformImage("cross", [("unknown", "unknown"), ("linux", "386")])
    var variants = image["variants"].array
    variants[1]["config"]["config"]["Labels"] = ["owner": "builder"]
    image["variants"] = .array(variants)
    #expect(try imageInspect(image, platform: "")["Architecture"] == "386")
    #expect(imageSummary(image)["Labels"] == ["owner": "builder"])
    #expect(try imageHistoryRows(image).isEmpty)
    #expect(imageVariant(image) == nil)
    #expect(storedImageVariant(image, platform: "linux/arm64") == nil)
    let multi = platformImage("multi", [("linux", "386"), ("linux", "amd64"), ("linux", "arm64")])
    #expect(try imageInspect(multi, platform: "")["Architecture"] == "arm64")
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func imagePlatformsDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let intel = platformImage("docker.io/library/intel:1", [("linux", "amd64")])
    await runtime.addImage(intel)
    // The native runtime normalizes short names; the fixture matches only stored names.
    await runtime.setImageLookupOverrides(["intel:1": intel])
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    func run(_ arguments: [String]) async throws -> (code: Int32, out: String, err: String) {
        let result = try await docker.run(arguments)
        return (
            result.code, String(decoding: result.stdout, as: UTF8.self),
            String(decoding: result.stderr, as: UTF8.self)
        )
    }
    do {
        // A pull without --platform fetches one platform: the host's, else amd64.
        await runtime.setRemotePlatforms(["linux/amd64", "linux/arm64/v8", "windows/amd64"])
        #expect(try await run(["pull", "-q", "mongo:8"]).code == 0)
        await runtime.setRemotePlatforms(["linux/amd64"])
        #expect(try await run(["pull", "-q", "redislabs/redismod"]).code == 0)
        #expect(try await run(["pull", "-q", "--platform", "linux/amd64", "alpine:3.22"]).code == 0)
        #expect(await runtime.pullPlatforms == ["linux/arm64", "linux/amd64", "linux/amd64"])
        await runtime.setRemotePlatforms(["linux/s390x"])
        let refused = try await run(["pull", "-q", "ibm/only:1"])
        #expect(refused.code != 0)
        #expect(
            refused.err.contains("no matching manifest for linux/arm64/v8 in the manifest list entries"),
            "\(refused.err)")
        #expect(await runtime.pullPlatforms.count == 3)

        // An amd64-only image is inspected and created for amd64, with Moby's warning.
        let inspected = try await run(["image", "inspect", "-f", "{{.Architecture}}", "intel:1"])
        #expect(inspected.out == "amd64\n", "\(inspected)")
        let created = try await run(["create", "intel:1"])
        #expect(created.code == 0, "\(created.err)")
        #expect(
            created.err.contains(
                "The requested image's platform (linux/amd64) does not match the detected host platform"
                    + " (linux/arm64/v8) and no specific platform was requested"), "\(created.err)")
        let id = created.out.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(store.snapshot().containers[id]?.platform == "linux/amd64")
        #expect(await runtime.lastRecord?.platform == "linux/amd64")

        // The host's platform needs no warning.
        let native = try await run(["create", "alpine:3.22"])
        #expect(native.code == 0 && !native.err.contains("WARNING"), "\(native.err)")
        let nativeID = native.out.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(store.snapshot().containers[nativeID]?.platform == "")
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

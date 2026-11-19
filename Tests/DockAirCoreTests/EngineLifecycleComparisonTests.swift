import Foundation
import Testing

@testable import DockAirCore

extension FixtureRuntime {
    fileprivate func configureLifecycleImage() {
        var image = fixtureImage
        image["configuration"]["name"] = "docker.io/library/alpine:3.21"
        image["configuration"]["descriptor"]["digest"] = .string("sha256:" + String(repeating: "a", count: 64))
        listedImages = [image]
        var racing = image
        var racingVariants = racing["variants"].array
        racingVariants[0]["config"]["config"]["Labels"] = ["wrong-target": "newer-image"]
        racing["variants"] = .array(racingVariants)
        imageLookupOverrides["127.0.0.1:5000/dockair-evidence:moving"] = racing
        failingTransferReference = "127.0.0.1:5000/rejected:v1"
        failTags(["127.0.0.1:5000/rejected:v1"])
        imageLoadReferences = ["docker.io/library/evt-result:v1"]
        // The fixture loader records its archive, not a registry. Supply the committed
        // image's metadata at the aliases used by the transfer methods.
        image["configuration"]["descriptor"]["digest"] = .string("sha256:" + String(repeating: "b", count: 64))
        var variants = image["variants"].array
        variants[0]["config"]["config"]["Labels"] = ["name": "shadow", "team": "ci"]
        image["variants"] = .array(variants)
        for ref in ["docker.io/library/evt-result:v1", "evt-result:v1", "127.0.0.1:5000/dockair-evidence:unique-v1"] {
            imageLookupOverrides[ref] = image
        }
    }
}

@Test(.enabled(if: (try? executablePath("node")) != nil && (try? executablePath("docker")) != nil))
func engineLifecycleComparison() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.configureLifecycleImage()
    let rootfs = directory + "/rootfs"
    try FileManager.default.createDirectory(atPath: rootfs, withIntermediateDirectories: true)
    try Data("fixture\n".utf8).write(to: URL(fileURLWithPath: rootfs + "/fixture"))
    let archive = directory + "/rootfs.tar"
    _ = try await ProcessRunner(binary: "/usr/bin/tar").checked(
        ["-cf", archive, "-C", rootfs, "fixture"], timeout: .seconds(10))
    await runtime.setExportContent(try Data(contentsOf: URL(fileURLWithPath: archive)))
    let process = ControlledProcess()
    await runtime.holdProcess(process)
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { entry in
        !["DOCKER", "COMPOSE", "BUILDX", "BUILDKIT", "DOCKAIR"].contains { entry.key.hasPrefix($0) }
    }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    do {
        // Model both guest exit and native teardown. The fixture doesn't run `true`.
        let exit = Task {
            try await eventually { await gateway.eventHistory.events.contains { $0["Action"] == "start" } }
            await runtime.stop("evt-first", seconds: 0, signal: nil)
            await process.finish(0)
        }
        defer { exit.cancel() }
        let result = try await ProcessRunner(binary: executablePath("node"), environment: environment).run(
            [
                root + "/scripts/tests/fixtures/engine-lifecycle-client.mjs", server.socket,
                try executablePath("docker"),
            ],
            timeout: .seconds(60))
        try await exit.value
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        // The redacted comparison row is captured in the focused verification log.
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("comparison-projection "))
        if ProcessInfo.processInfo.environment["DOCKAIR_TEST_EVENT_PROJECTION"] == "1" {
            print(String(decoding: result.stdout, as: UTF8.self))
        }
        await gateway.closeStreams()
        await server.stop()
    } catch {
        await gateway.closeStreams()
        await server.stop()
        throw error
    }
}

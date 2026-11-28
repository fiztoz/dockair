import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_TESTCONTAINERS"] == "1"))
func nativeTestcontainersNode() async throws {
    try await runNodeTestcontainers(
        script: "verify.mjs", arguments: [String(try availablePort()), "dockair-testcontainers-" + newID().prefix(10)],
        receipt: "testcontainers-native-ok")
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_TESTCONTAINERS"] == "1"))
func nativeTestcontainersNodeNetwork() async throws {
    try await runNodeTestcontainers(
        script: "verify-network.mjs", arguments: ["--name"], receipt: "testcontainers-network-ok")
}

private let nativeNetworkConnectEnabled =
    ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
    && ProcessInfo.processInfo.environment["DOCKAIR_TEST_NETWORK_CONNECT"] == "1"

@Test(.enabled(if: nativeNetworkConnectEnabled))
func nativeTestcontainersNodeNetworkAliases() async throws {
    try await runNodeTestcontainers(
        script: "verify-network.mjs", arguments: ["--aliases"], receipt: "testcontainers-aliases-ok",
        verifyInventory: true)
}

@Test(.enabled(if: nativeNetworkConnectEnabled))
func nativeNetworkConnectAfterFileCopy() async throws {
    let name = "da-connect-" + newID().prefix(12)
    try await runNodeTestcontainers(
        script: "verify-prestart-connect.mjs", arguments: [String(name), "--dockair"],
        receipt: "testcontainers-prestart-connect-ok", verifyInventory: true, temporaryTag: String(name) + ":probe")
}

private func runNodeTestcontainers(
    script: String, arguments: [String], receipt: String, verifyInventory: Bool = false, temporaryTag: String? = nil
) async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    let example = root + "/examples/testcontainers"
    guard FileManager.default.fileExists(atPath: example + "/node_modules/testcontainers/package.json") else {
        throw invalid("install the pinned test client first: npm ci --prefix examples/testcontainers --ignore-scripts")
    }
    let runtime = try await NativeRuntime()
    let baseline = verifyInventory ? try await capturePhase2Profile(runtime) : nil
    if let baseline {
        for image in ["alpine:3.22", "python:3.12-alpine", serviceDNSImage] { _ = try await runtime.image(image) }
        if let state = baseline.containers[defaultAnchorName] {
            let anchor = try await runtime.container(defaultAnchorName)
            try #require(
                state == "running" && ownsDefaultAnchor(anchor), "preserve the existing default network anchor")
        }
    }
    let tag = try temporaryTag.map { try runtime.normalizeImageReference($0) }
    if let tag, let baseline { try #require(!baseline.images.contains { $0.hasPrefix(tag + "|") }) }
    let directory = try temporaryDirectory()
    let store = try Store(directory: directory + "/state")
    defer {
        let snapshot = store.snapshot()
        if snapshot.containers.isEmpty && snapshot.networks.isEmpty && snapshot.volumes.isEmpty {
            try? FileManager.default.removeItem(atPath: directory)
        } else {
            Issue.record("Node Testcontainers cleanup left owned resources. Store retained at \(directory)")
        }
    }
    let gateway = Gateway(store: store, runtime: runtime, anchorDefaultNetwork: verifyInventory)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("TESTCONTAINERS_") && $0.key != "DEBUG"
    }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["TESTCONTAINERS_HOST_OVERRIDE"] = "127.0.0.1"
    environment["TESTCONTAINERS_RYUK_DISABLED"] = "true"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    @Sendable func cleanup() async {
        // A failed start may not return a Node handle. The private store and the gateway's
        // ownership checks identify exactly which workloads, DNS helpers and networks we own.
        for record in store.snapshot().containers.values {
            if let request = try? Request(method: "DELETE", uri: "/containers/" + record.id + "?force=1&v=1") {
                _ = await gateway.handle(request)
            }
        }
        for id in store.snapshot().networks.keys {
            if let request = try? Request(method: "DELETE", uri: "/networks/" + id) {
                _ = await gateway.handle(request)
            }
        }
        for name in store.snapshot().volumes.keys {
            if let request = try? Request(method: "DELETE", uri: "/volumes/" + name) {
                _ = await gateway.handle(request)
            }
        }
        if let tag, (try? await runtime.images().contains { $0["buildReference"].string == tag }) == true {
            do { try await runtime.untagImage(tag) } catch { Issue.record("test image cleanup failed: \(error)") }
        }
        await server.stop()
        if let baseline, baseline.containers[defaultAnchorName] == nil {
            do {
                if let anchor = try await runtime.containers().first(where: { $0["id"].string == defaultAnchorName }),
                    await gateway.ownsLocalDefaultAnchor(anchor)
                {
                    try await runtime.delete(defaultAnchorName, force: true)
                }
            } catch { Issue.record("default network anchor cleanup failed: \(error)") }
        }
    }
    do {
        let result = try await ProcessRunner(binary: try executablePath("node"), environment: environment).run(
            [example + "/" + script] + arguments,
            timeout: .seconds(180))
        if verifyInventory { print(String(decoding: result.stdout, as: UTF8.self)) }
        #expect(result.code == 0, "\(String(decoding: result.stdout + result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains(receipt))
        let remaining = store.snapshot()
        #expect(
            remaining.containers.isEmpty && remaining.networks.isEmpty && remaining.volumes.isEmpty,
            "Testcontainers did not remove its resources")
        await cleanup()
        if let baseline {
            try #require(try await capturePhase2Profile(runtime) == baseline, "the full native inventory must match")
            print(
                "Restored \(baseline.containers.count) containers, \(baseline.networks.count) networks, \(baseline.volumes.count) volumes and \(baseline.images.count) image references."
            )
        }
    } catch {
        await cleanup()
        throw error
    }
}

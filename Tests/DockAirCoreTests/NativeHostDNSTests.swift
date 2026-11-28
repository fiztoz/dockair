import Foundation
import Testing

@testable import DockAirCore

private let hostDNSEnvironment = ProcessInfo.processInfo.environment
private let directHostDNSEnabled =
    hostDNSEnvironment["DOCKAIR_TEST_RUNTIME"] != nil && hostDNSEnvironment["DOCKAIR_TEST_HOST_DNS"] == "1"
private let systemHostDNSEnabled = hostDNSEnvironment["DOCKAIR_TEST_HOST_DNS_SYSTEM"] == "1"

@Test(.enabled(if: directHostDNSEnabled && !systemHostDNSEnabled))
func nativeHostDNSCompose() async throws { try await runNativeHostDNS(systemResolver: false) }

@Test(.enabled(if: directHostDNSEnabled && systemHostDNSEnabled))
func nativeHostDNSSystemResolver() async throws { try await runNativeHostDNS(systemResolver: true) }

private func runNativeHostDNS(systemResolver: Bool) async throws {
    let runtime = try await NativeRuntime()
    for image in ["python:3.12-alpine", serviceDNSImage] { _ = try await runtime.image(image) }
    let baseline = try await capturePhase2Profile(runtime)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let directory = try temporaryDirectory()
    let project = "hostdns-" + String(newID().prefix(12))
    let domain = systemResolver ? try #require(hostDNSEnvironment["DOCKAIR_TEST_HOST_DNS_DOMAIN"]) : "dockair.test"
    let port = systemResolver ? try #require(hostDNSEnvironment["DOCKAIR_TEST_HOST_DNS_PORT"]) : "0"
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    do {
        var environment = hostDNSEnvironment.filter {
            !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("COMPOSE_") && !$0.key.hasPrefix("DOCKAIR_")
                && !$0.key.hasPrefix("BUILDX_")
        }
        environment["DOCKER_CONFIG"] = directory + "/client"
        environment["DOCKER_HOST"] = "unix://" + server.socket
        let plugins = directory + "/client/cli-plugins"
        try privateDirectory(plugins)
        try FileManager.default.createSymbolicLink(
            atPath: plugins + "/docker-compose", withDestinationPath: try executablePath("docker-compose"))
        try Data(project.utf8).write(to: URL(fileURLWithPath: directory + "/host-dns-project"))
        let verifier = ProcessRunner(binary: try executablePath("node"), environment: environment)
        let binary = hostDNSEnvironment["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
        let result = try await verifier.run(
            [
                root.appendingPathComponent("examples/compose-dns/verify-host.mjs").path,
                directory, project, binary, domain, port, systemResolver ? "system" : "direct",
            ], timeout: .seconds(240))
        print(String(decoding: result.stdout, as: UTF8.self))
        try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        try #require(store.snapshot().containers.isEmpty && store.snapshot().networks.isEmpty)
    } catch {
        // The store and gateway are private to this fixture, including on a partial Compose up.
        for record in store.snapshot().containers.values {
            _ = await gateway.handle(try Request(method: "DELETE", uri: "/containers/\(record.id)?force=true"))
        }
        for network in store.snapshot().networks.keys {
            _ = await gateway.handle(try Request(method: "DELETE", uri: "/networks/\(network)"))
        }
        await server.stop()
        if try await capturePhase2Profile(runtime) == baseline {
            try FileManager.default.removeItem(atPath: directory)
        } else {
            Issue.record("Native inventory changed; retained fixture \(directory)")
        }
        throw error
    }
    await server.stop()
    try #require(try await capturePhase2Profile(runtime) == baseline, "retained fixture \(directory)")
    try FileManager.default.removeItem(atPath: directory)
    print(
        "Host DNS restored \(baseline.containers.count) containers, \(baseline.networks.count) networks, \(baseline.volumes.count) volumes and \(baseline.images.count) image references."
    )
}

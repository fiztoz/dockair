import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_NETWORK_PRIORITY"] == "1"))
func nativeDockAirComposeNetworkPriority() async throws {
    let env = ProcessInfo.processInfo.environment
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary = env["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    try await verifyNetworkPriority(client: "dockair", arguments: [binary])
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_NETWORK_PRIORITY_REFERENCE"] == "1"))
func nativeDockerComposeNetworkPriorityReference() async throws {
    try await verifyNetworkPriority(client: "docker", arguments: [])
}

private func verifyNetworkPriority(client: String, arguments: [String]) async throws {
    try #require(
        ProcessInfo.processInfo.environment["DOCKAIR_INIT_IMAGE"] == nil, "priority checks require stock guests")
    let result = try await runComposeVerifier(
        kind: "compose-priority", script: "examples/compose-multinet/verify-priority.mjs",
        label: "compose-priority-" + client, images: ["alpine:3.22", "python:3.12-alpine", serviceDNSImage],
        timeout: .seconds(300), arguments: [client] + arguments)
    #expect(result.output.contains("compose-network-priority-ok client=\(client) rounds=2"))
    #expect(result.gatewayRestarts == 0)
}

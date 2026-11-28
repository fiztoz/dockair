import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_EXTRA_HOSTS"] == "1"))
func nativeDockAirComposeExtraHosts() async throws {
    try await verifyComposeExtraHosts(client: "dockair")
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_EXTRA_HOSTS_REFERENCE"] == "1"))
func nativeDockerComposeExtraHostsReference() async throws {
    try await verifyComposeExtraHosts(client: "docker")
}

private func verifyComposeExtraHosts(client: String) async throws {
    let env = ProcessInfo.processInfo.environment
    try #require(env["DOCKAIR_INIT_IMAGE"] == nil, "Compose extra_hosts acceptance uses stock guests")
    var arguments = [client]
    if client == "dockair" {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let binary = env["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
        _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
        arguments.append(binary)
    }
    let result = try await runComposeVerifier(
        kind: "compose-extra-hosts", script: "examples/compose-dns/verify-extra-hosts.mjs",
        label: "compose-extra-hosts-" + client, images: ["python:3.12-alpine", serviceDNSImage],
        timeout: .seconds(300), arguments: arguments)
    #expect(result.output.contains("compose-extra-hosts-ok client=\(client)"))
    #expect(result.gatewayRestarts == 0)
}

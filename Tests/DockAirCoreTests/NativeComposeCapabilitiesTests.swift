import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_CAPABILITIES"] == "1"))
func nativeDockAirComposeCapabilities() async throws {
    try await verifyComposeCapabilities(client: "dockair")
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_CAPABILITIES_REFERENCE"] == "1"))
func nativeDockerComposeCapabilitiesReference() async throws {
    try await verifyComposeCapabilities(client: "docker")
}

private func verifyComposeCapabilities(client: String) async throws {
    let env = ProcessInfo.processInfo.environment
    try #require(env["DOCKAIR_INIT_IMAGE"] == nil, "Compose capability acceptance uses stock guests")
    var arguments = [client]
    if client == "dockair" {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let binary = env["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
        _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
        arguments.append(binary)
    }
    let result = try await runComposeVerifier(
        kind: "compose-capabilities", script: "examples/compose-development/verify-capabilities.mjs",
        label: "compose-capabilities-" + client, images: ["alpine:3.22"], timeout: .seconds(300), arguments: arguments)
    #expect(result.output.contains("compose-capabilities-ok client=\(client)"))
    #expect(result.gatewayRestarts == 0)
}

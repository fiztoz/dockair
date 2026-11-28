import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_RUN"] == "1"))
func nativeDockAirComposeRun() async throws {
    try await verifyOneOff(client: "dockair")
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_RUN_REFERENCE"] == "1"))
func nativeDockerComposeRunReference() async throws {
    try await verifyOneOff(client: "docker")
}

private func verifyOneOff(client: String) async throws {
    try #require(
        ProcessInfo.processInfo.environment["DOCKAIR_INIT_IMAGE"] == nil, "Compose run acceptance uses stock guests")
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    let result = try await runComposeVerifier(
        kind: "compose-run", script: "examples/compose-run/verify.mjs", label: "compose-run-" + client,
        images: ["python:3.12-alpine", "node:22-alpine", serviceDNSImage], timeout: .seconds(420),
        arguments: client == "dockair" ? [client, binary] : [client], logCollector: binary)
    #expect(result.output.contains("compose-run-ok client=\(client)"))
    #expect(result.gatewayRestarts == 0)
}

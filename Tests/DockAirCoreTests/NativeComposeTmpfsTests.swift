import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_TMPFS"] == "1"))
func nativeDockAirComposeTmpfs() async throws {
    try await verifyComposeTmpfs(client: "dockair")
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_TMPFS_REFERENCE"] == "1"))
func nativeDockerComposeTmpfsReference() async throws {
    try await verifyComposeTmpfs(client: "docker")
}

private func verifyComposeTmpfs(client: String) async throws {
    let env = ProcessInfo.processInfo.environment
    try #require(env["DOCKAIR_INIT_IMAGE"] == nil, "Compose tmpfs acceptance uses stock guests")
    var arguments = [client]
    if client == "dockair" {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let binary = env["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
        _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
        arguments.append(binary)
    }
    let result = try await runComposeVerifier(
        kind: "compose-tmpfs", script: "examples/compose-development/verify-tmpfs.mjs",
        label: "compose-tmpfs-" + client,
        images: ["python:3.12-alpine"], timeout: .seconds(300), arguments: arguments)
    #expect(result.output.contains("compose-tmpfs-ok client=\(client)"))
    #expect(result.gatewayRestarts == 0)
}

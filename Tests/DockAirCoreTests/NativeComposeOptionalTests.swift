import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_OPTIONAL"] == "1"))
func nativeDockAirComposeOptionalDependencies() async throws {
    let env = ProcessInfo.processInfo.environment
    try #require(env["DOCKAIR_INIT_IMAGE"] == nil, "optional-dependency acceptance requires stock Apple Container")
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary = env["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    let result = try await runComposeVerifier(
        kind: "compose-optional", script: "examples/compose-optional/verify.mjs", label: "compose-optional",
        images: ["alpine:3.22"], timeout: .seconds(390), arguments: [binary])
    #expect(result.output.contains("compose-optional-dependencies-ok"))
    #expect(result.gatewayRestarts == 0)
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_ORDER"] == "1"))
func nativeDockAirComposeDependencyOrder() async throws {
    let env = ProcessInfo.processInfo.environment
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary = env["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    try await verifyDependencyOrder(client: "dockair", arguments: [binary])
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_ORDER_REFERENCE"] == "1"))
func nativeDockerComposeDependencyOrderReference() async throws {
    try await verifyDependencyOrder(client: "docker", arguments: [])
}

private func verifyDependencyOrder(client: String, arguments: [String]) async throws {
    try #require(
        ProcessInfo.processInfo.environment["DOCKAIR_INIT_IMAGE"] == nil, "order acceptance requires stock guests")
    let result = try await runComposeVerifier(
        kind: "compose-order", script: "examples/compose-optional/verify-order.mjs", label: "compose-order-" + client,
        images: ["alpine:3.22"], timeout: .seconds(300), arguments: [client] + arguments)
    #expect(result.output.contains("compose-order-ok client=\(client) checks=5"))
    #expect(result.gatewayRestarts == 0)
}

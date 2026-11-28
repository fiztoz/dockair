import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_RESTART"] == "1"))
func nativeDockAirComposeRestartPropagation() async throws {
    let env = ProcessInfo.processInfo.environment
    try #require(env["DOCKAIR_INIT_IMAGE"] == nil, "restart propagation acceptance requires stock Apple Container")
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary = env["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    let build = env["DOCKAIR_TEST_BUILD"] == "1"
    let result = try await runComposeVerifier(
        kind: "compose-restart", script: "examples/compose-restart/verify.mjs", label: "compose-restart",
        images: ["alpine:3.22"], timeout: .seconds(build ? 900 : 600),
        arguments: [binary] + (build ? ["--build"] : []), allowManagedBuild: build)
    #expect(result.output.contains("compose-restart-propagation-ok"))
    if build { #expect(result.output.contains("Watch rebuild passed")) }
    #expect(result.gatewayRestarts == 0)
}

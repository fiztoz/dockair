import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_BUILD_CONTEXTS"] == "1"))
func nativeDockAirComposeSiblingBuildContexts() async throws {
    let env = ProcessInfo.processInfo.environment
    try #require(env["DOCKAIR_INIT_IMAGE"] == nil, "Use stock Apple guests")
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary = env["DOCKAIR_TEST_BINARY"] ?? repo.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    let result = try await runComposeVerifier(
        kind: "compose-sibling-build", script: "examples/compose-build/verify-sibling.mjs",
        label: "compose-sibling-build", images: ["alpine:3.22"], timeout: .seconds(420),
        arguments: [binary], allowManagedBuild: true)
    try #require(result.output.contains("compose-sibling-build-ok") && result.gatewayRestarts == 0)
}

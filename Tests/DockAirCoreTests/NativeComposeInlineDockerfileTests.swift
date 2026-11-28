import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_INLINE"] == "1"))
func nativeDockAirComposeInlineDockerfile() async throws {
    let env = ProcessInfo.processInfo.environment
    try #require(env["DOCKAIR_INIT_IMAGE"] == nil, "use stock Apple guests for Dockerfile inline acceptance")
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary = env["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    let result = try await runComposeVerifier(
        kind: "compose-inline", script: "examples/compose-build/verify-inline.mjs", label: "compose-inline",
        images: ["alpine:3.22"], timeout: .seconds(350), arguments: [binary], allowManagedBuild: true)
    try #require(result.output.contains("compose-inline-ok") && result.gatewayRestarts == 0)
}

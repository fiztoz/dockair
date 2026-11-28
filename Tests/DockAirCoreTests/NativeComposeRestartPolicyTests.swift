import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_RESTART_POLICY"] == "1"))
func nativeDockAirComposeRestartPolicy() async throws {
    let env = ProcessInfo.processInfo.environment
    try #require(env["DOCKAIR_INIT_IMAGE"] == nil, "use stock Apple guests for Compose restart-policy acceptance")
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary = env["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    let run = try await runComposeVerifier(
        kind: "compose-restart-policy", script: "examples/compose-restart/verify-policy.mjs",
        label: "compose-restart-policy", images: ["alpine:3.22"], timeout: .seconds(180), arguments: [binary],
        logCollector: binary)
    try #require(run.gatewayRestarts == 0 && run.output.contains("compose-restart-policy-ok"))
}

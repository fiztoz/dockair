import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_INTERNAL_NETWORK"] == "1"))
func nativeDockAirComposeInternalNetwork() async throws {
    let env = ProcessInfo.processInfo.environment
    try #require(env["DOCKAIR_INIT_IMAGE"] == nil, "Use stock Apple guests")
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary = env["DOCKAIR_TEST_BINARY"] ?? repo.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    let publicProbe = env["DOCKAIR_TEST_COMPOSE_INTERNAL_EGRESS"] == "1"
    let result = try await runComposeVerifier(
        kind: "compose-internal-network", script: "examples/compose-dns/verify-internal-network.mjs",
        label: "compose-internal-network", images: ["python:3.12-alpine", serviceDNSImage], timeout: .seconds(330),
        arguments: [binary, publicProbe ? "registry" : "local"])
    try #require(result.output.contains("compose-internal-network-ok") && result.gatewayRestarts == 0)
    if publicProbe {
        try #require(
            result.output.contains("registry-tcp-control-ok") && result.output.contains("registry-dns-control-ok"))
    }
}

import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_REPLICAS"] == "1"))
func nativeDockAirComposeReplicas() async throws {
    let env = ProcessInfo.processInfo.environment
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary = env["DOCKAIR_TEST_BINARY"] ?? repo.appendingPathComponent("bin/dockair").path
    let binaries = [binary] + (env["DOCKAIR_TEST_PREVIOUS_BINARY"].map { [$0] } ?? [])
    for path in binaries {
        _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", path])
    }
    let result = try await runComposeVerifier(
        kind: "compose-replicas", script: "examples/compose-replicas/verify.mjs", label: "compose-replicas",
        images: ["python:3.12-alpine", serviceDNSImage], timeout: .seconds(600), arguments: binaries)
    #expect(result.output.contains("replica lifecycle verified"))
    #expect(result.gatewayRestarts == 1)
}

import Foundation
import Testing

@testable import DockAirCore

/// A cached-image-only Compose Watch workflow against a private gateway.
/// This does not start the shared builder, pull images or collect image blobs.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_WATCH"] == "1"))
func nativeComposeWatch() async throws {
    let run = try await runComposeVerifier(
        kind: "compose-watch", script: "examples/compose-watch/verify.mjs", label: "native-compose-watch",
        images: ["python:3.12-alpine"], timeout: .seconds(480))
    try #require(run.output.contains("compose-watch-ok"), "the verifier must report a completed run")
    try #require(
        run.output.contains("compose-watch-recovery-ok"),
        "the native fixture must actually replace its private gateway while watch stays alive")
    #expect(run.gatewayRestarts >= 1, "the private gateway must have been replaced through the handshake")
}

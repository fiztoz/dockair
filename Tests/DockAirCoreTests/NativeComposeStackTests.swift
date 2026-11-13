import Foundation
import Testing

@testable import DockAirCore

/// A cached-image-only web app + PostgreSQL + Redis development workflow
/// against a private gateway: health-gated startup, service DNS, Compose Watch
/// code reload and migrations, app and gateway restarts, ext4 persistence
/// across down/up and project-only teardown. Nothing is built or pulled.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_STACK"] == "1"))
func nativeComposeStack() async throws {
    let run = try await runComposeVerifier(
        kind: "compose-stack", script: "examples/compose-stack/verify.mjs", label: "native-compose-stack",
        images: ["python:3.12-alpine", "postgres:17.6-alpine", "redis:7.4.5-alpine", serviceDNSImage],
        timeout: .seconds(900))
    try #require(run.output.contains("compose-stack-ok"), "the verifier must report a completed run")
    try #require(
        run.output.contains("compose-stack-recovery-ok"),
        "the native fixture must actually replace its private gateway while the stack keeps running")
    #expect(run.gatewayRestarts == 1, "the private gateway must have been replaced exactly once")
}

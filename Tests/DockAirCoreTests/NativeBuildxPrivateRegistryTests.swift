import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_DOCKER_DRIVER_PRIVATE_FROM"] == "1"))
func nativeDockerDriverBuildsFromAuthenticatedRegistry() async throws {
    let runtime = try await NativeRuntime()
    let baseline = try await capturePhase2Profile(runtime)
    let original = try #require(baseline.containers["buildkit"])
    try #require(["running", "stopped"].contains(original))
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let token = String(newID().prefix(20))
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let script = root.appendingPathComponent("scripts/verify-buildx-registry-push.py").path
    let binary =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    func restore() async throws {
        if original == "stopped", containerState(try await runtime.container("buildkit")) == "running" {
            try await runtime.stop("buildkit", seconds: 10, signal: nil)
        }
        try #require(try await capturePhase2Profile(runtime) == baseline, "private FROM changed native inventory")
    }
    do {
        let python = ProcessRunner(
            binary: try executablePath("python3"), environment: ProcessInfo.processInfo.environment)
        let result = try await python.checked(
            [script, directory, token, binary, "--private-from"], timeout: .seconds(300))
        print(String(decoding: result, as: UTF8.self))
    } catch {
        do { try await restore() } catch { Issue.record("Private FROM cleanup failed: \(error)") }
        throw error
    }
    try await restore()
    print("Restored the original builder state and \(baseline.images.count) exact image references and digests.")
}

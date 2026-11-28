import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_IDE_COMPOSE_REBUILD"] == "1"))
func nativeDevContainersComposeEditorRebuild() async throws {
    let runtime = try await NativeRuntime()
    let before = try await capturePhase2Profile(runtime)
    let builder = try #require(before.containers["buildkit"])
    try #require(before.containers.count == 1 && ["running", "stopped"].contains(builder))
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let script = root.appendingPathComponent("examples/devcontainers/verify-ide-rebuild.mjs").path
    func restoreInventory() async throws {
        if builder == "stopped", try await runtime.container("buildkit")["status"]["state"].string == "running" {
            try await runtime.stop("buildkit", seconds: 10, signal: nil)
        }
        try #require(try await capturePhase2Profile(runtime) == before, "expected the original Apple SDK inventory")
    }
    do {
        let env = ProcessInfo.processInfo.environment.filter {
            [
                "HOME", "PATH", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "TERM", "__CF_USER_TEXT_ENCODING",
                "DOCKAIR_IDE_MEMORY", "DOCKAIR_INIT_IMAGE",
            ].contains($0.key) || $0.key.hasPrefix("LC_")
        }
        let result = try await ProcessRunner(binary: "node", environment: env).run(
            [script, "--compose"], timeout: .seconds(1700))
        let stdout = String(decoding: result.stdout, as: UTF8.self)
        print(stdout)
        try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        try #require(
            stdout.contains("devcontainers-editor-rebuild-ok") && stdout.contains("Editor Rebuild cleanup verified."))
    } catch {
        do { try await restoreInventory() } catch { Issue.record("Editor rebuild cleanup failed: \(error)") }
        throw error
    }
    try await restoreInventory()
}

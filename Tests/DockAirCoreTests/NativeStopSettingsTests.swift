import Foundation
import Testing

@testable import DockAirCore

/// `--stop-signal` reaches the guest's PID 1 on `docker stop`, and
/// `--stop-timeout` bounds the wait for a process that ignores SIGTERM.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeStopSignalAndTimeout() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    var created: [String] = []
    func call(_ arguments: [String]) async throws -> String {
        let result = try await docker.run(arguments, timeout: .seconds(120))
        try #require(result.code == 0, "\(arguments): \(String(decoding: result.stderr, as: UTF8.self))")
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func cleanup() async {
        for id in created { _ = try? await docker.run(["rm", "-f", id], timeout: .seconds(60)) }
        await server.stop()
    }
    do {
        try await ensureNativeImage(runtime, "alpine:3.22")
        // PID 1 reports which signal arrived and exits 0 only for SIGINT.
        let script =
            "trap 'echo got-INT; exit 0' INT; trap 'echo got-TERM; exit 3' TERM; echo ready; "
            + "while true; do sleep 0.2; done"
        let graceful = try await call([
            "run", "-d", "--network", "none", "--stop-signal", "SIGINT", "alpine:3.22", "sh", "-c", script,
        ])
        created.append(graceful)
        try await eventually { (try? await call(["logs", graceful]))?.contains("ready") == true }
        _ = try await call(["stop", graceful])
        #expect(try await call(["logs", graceful]).contains("got-INT"))
        #expect(try await call(["inspect", "--format", "{{.State.ExitCode}}", graceful]) == "0")

        // SIGTERM is ignored, so only the one-second StopTimeout ends this run, not the default ten.
        let stubborn = try await call([
            "run", "-d", "--network", "none", "--stop-timeout", "1", "alpine:3.22", "sh", "-c",
            "trap '' TERM; echo ready; while true; do sleep 0.2; done",
        ])
        created.append(stubborn)
        try await eventually { (try? await call(["logs", stubborn]))?.contains("ready") == true }
        let started = ContinuousClock.now
        _ = try await call(["stop", stubborn])
        let elapsed = ContinuousClock.now - started
        #expect(elapsed < .seconds(7), "stop took \(elapsed)")
        #expect(try await call(["inspect", "--format", "{{.State.Running}}", stubborn]) == "false")
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}

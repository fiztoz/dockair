import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func healthTransitionIdentityDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.holdProcess(ControlledProcess())
    await runtime.probe(code: 1)
    let gateway = Gateway(store: try Store(directory: directory + "/store"), runtime: runtime)
    var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    env["DOCKER_CONFIG"] = directory + "/config"
    try privateDirectory(directory + "/config")
    let docker = try ProcessRunner(binary: executablePath("docker"), environment: env)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    do {
        func cli(_ args: [String]) async throws -> String {
            let result = try await docker.run(["--host", "unix://" + server.socket] + args, timeout: .seconds(10))
            try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
            return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let id = try await cli([
            "create", "--pull=never", "--name", "health-first", "--health-cmd", "probe", "--health-interval", "50ms",
            "--health-retries", "1", "alpine:3.22", "true",
        ])
        _ = try await cli(["start", id])
        try await eventually { await gateway.healthStates[id]?.status == "unhealthy" }
        _ = try await cli(["rename", id, "health-second"])
        await runtime.probe(code: 0)
        try await eventually { await gateway.healthStates[id]?.status == "healthy" }
        let rows = try await cli([
            "events", "--since", "1", "--until", String(format: "%.6f", Date().timeIntervalSince1970), "--filter",
            "image=alpine", "--filter", "event=health_status", "--format",
            "{{.Action}} {{.Actor.Attributes.name}} {{.Actor.Attributes.image}}",
        ])
        #expect(
            rows.components(separatedBy: "\n") == [
                "health_status: unhealthy health-first alpine:3.22", "health_status: healthy health-second alpine:3.22",
            ])
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

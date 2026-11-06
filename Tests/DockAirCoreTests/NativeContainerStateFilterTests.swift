import Foundation
import Testing

@testable import DockAirCore

/// Explicit opt-in: one short-lived isolated VM and one never-started record.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_CONTAINER_STATE_FILTERS"] == "1"))
func nativeDockerContainerStateFilters() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    _ = try await runtime.image("alpine:3.22")
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let binary = try executablePath("docker")
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    environment["DOCKER_HOST"] = "unix://" + server.socket
    let docker = ProcessRunner(binary: binary, environment: environment)
    let exitedName = "dockair-exit-filter-" + newID().prefix(12)
    let createdName = "dockair-created-filter-" + newID().prefix(12)
    func names(_ args: [String]) async throws -> [String] {
        let result = try await docker.run(["ps"] + args + ["--format", "{{.Names}}"])
        try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        return String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map(String.init)
    }
    func cleanup() async {
        for record in store.snapshot().containers.values {
            _ = try? await docker.run(["rm", "-f", record.id], timeout: .seconds(30))
            if let native = try? await runtime.container(record.runtimeName),
                native["configuration"]["labels"]["io.dockair.id"].string == record.id
            {
                try? await runtime.delete(record.runtimeName, force: true)
            }
        }
        await server.stop()
    }
    do {
        let run = try await docker.run(
            [
                "run", "-d", "--pull=never", "--name", String(exitedName), "--network", "none", "--memory", "256m",
                "--cpus", "1", "alpine:3.22", "sh", "-c", "exit 7",
            ], timeout: .seconds(60))
        try #require(run.code == 0, "\(String(decoding: run.stderr, as: UTF8.self))")
        let wait = try await docker.run(["wait", String(exitedName)], timeout: .seconds(30))
        try #require(wait.code == 0, "\(String(decoding: wait.stderr, as: UTF8.self))")
        #expect(String(decoding: wait.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "7")
        let exited = try store.container(String(exitedName))
        #expect(exited.exitCode == 7 && exited.observedStart != nil)
        let deadline = ContinuousClock.now + .seconds(20)
        while try await runtime.container(exited.runtimeName)["status"]["state"].string != "stopped" {
            guard ContinuousClock.now < deadline else {
                throw APIError(500, "native state-filter test did not finish teardown")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let created = try await docker.run(
            ["create", "--pull=never", "--name", String(createdName), "--network", "none", "alpine:3.22", "true"])
        try #require(created.code == 0, "\(String(decoding: created.stderr, as: UTF8.self))")
        #expect(try await names(["--filter", "status=exited"]) == [String(exitedName)])
        #expect(try await names(["--filter", "status=created"]) == [String(createdName)])
        #expect(try await names(["--filter", "exited=7"]).isEmpty)
        #expect(try await names(["--all", "--filter", "exited=7"]) == [String(exitedName)])
        #expect(try await names(["--all", "--filter", "exited=0"]).isEmpty)
        #expect(try await names(["--filter", "status=exited", "--filter", "exited=7"]) == [String(exitedName)])
        #expect(try await names(["--last", "1", "--filter", "exited=7"]) == [String(exitedName)])
        let removed = try await docker.run(["rm", String(exitedName), String(createdName)], timeout: .seconds(30))
        #expect(removed.code == 0, "\(String(decoding: removed.stderr, as: UTF8.self))")
        #expect(store.snapshot().containers.isEmpty)
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}

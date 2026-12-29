import Foundation
import Testing

@testable import DockAirCore

/// Explicit opt-in: one disposable, network-isolated cached Alpine container.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_CONTAINER_SIZE"] == "1"))
func nativeDockerContainerSize() async throws {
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
    let name = "dockair-size-" + newID().prefix(12)
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let cli = ProcessRunner(
        binary: repo.appendingPathComponent(".build/debug/dockair").path,
        environment: ["HOME": directory, "DOCKAIR_SOCKET": server.socket])
    func resources() async throws -> JSON {
        let data = try await cli.checked(["resources", "--json"])
        let rows = try JSON.decode(data)["containers"].array
        try #require(rows.count == 1)
        try #require(rows[0]["name"].string == name)
        return rows[0]
    }
    func cleanup() async {
        for record in store.snapshot().containers.values {
            _ = try? await docker.run(["rm", "-f", record.id], timeout: .seconds(30))
            // Only our label allows fallback cleanup if the HTTP path failed.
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
                "run", "-d", "--pull=never", "--name", String(name), "--network", "none", "--memory", "256m",
                "--cpus", "1", "alpine:3.22", "sh", "-c",
                "printf sized > /dockair-size-marker; while [ ! -e /finish ]; do sleep 0.1; done",
            ], timeout: .seconds(60))
        try #require(run.code == 0, "\(String(decoding: run.stderr, as: UTF8.self))")
        let live = try await resources()
        #expect(live["state"] == "running")
        #expect(live["memoryUsageBytes"].int > 0)
        #expect(live["memoryLimitBytes"].int > 0)
        #expect(live["diskBytes"].int > 0)
        let table = String(decoding: try await cli.checked(["resources"]), as: UTF8.self)
        #expect(table.contains(name) && table.contains("running") && table.contains("MiB"))
        _ = try await docker.checked(["exec", String(name), "touch", "/finish"])
        let wait = try await docker.run(["wait", String(name)], timeout: .seconds(30))
        try #require(wait.code == 0, "\(String(decoding: wait.stderr, as: UTF8.self))")
        #expect(String(decoding: wait.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "0")
        let record = try store.container(String(name))
        let deadline = ContinuousClock.now + .seconds(20)
        while try await runtime.container(record.runtimeName)["status"]["state"].string != "stopped" {
            guard ContinuousClock.now < deadline else {
                throw APIError(500, "native test container did not finish teardown")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let expected = try await runtime.containerDiskUsage(record.runtimeName)
        #expect(expected > 0)
        let stopped = try await resources()
        #expect(stopped["state"] == "exited")
        #expect(stopped["diskBytes"].int == expected)
        #expect(stopped["memoryUsageBytes"] == .null && stopped["memoryLimitBytes"] == .null)
        let inspect = try await docker.run(["container", "inspect", "--size", String(name)])
        #expect(inspect.code == 0, "\(String(decoding: inspect.stderr, as: UTF8.self))")
        let entry = try #require(JSON.decode(inspect.stdout).array.first)
        #expect(entry["SizeRw"].int == expected && entry["SizeRootFs"].int == expected)
        let list = try await gateway.handle(
            Request(method: "GET", uri: "/containers/json?all=1&size=1"))
        let row = try #require(JSON.decode(list.body).array.first)
        #expect(list.status == 200 && row["SizeRw"].int == expected && row["SizeRootFs"].int == expected)
        let ps = try await docker.run(["ps", "--all", "--size", "--format", "{{json .}}"])
        #expect(ps.code == 0, "\(String(decoding: ps.stderr, as: UTF8.self))")
        #expect(try JSON.decode(ps.stdout)["Size"].string.contains("virtual"))
        let df = await gateway.handle(try Request(method: "GET", uri: "/system/df?type=container"))
        #expect(try JSON.decode(df.body)["Containers"].array.first?["SizeRw"].int == expected)
        let removed = try await docker.run(["rm", String(name)], timeout: .seconds(30))
        #expect(removed.code == 0, "\(String(decoding: removed.stderr, as: UTF8.self))")
        #expect(store.snapshot().containers.isEmpty)
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}

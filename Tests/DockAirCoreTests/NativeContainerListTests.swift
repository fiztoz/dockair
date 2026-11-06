import Foundation
import Testing

@testable import DockAirCore

/// Three disposable native records from cached Alpine; their VMs never start.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_CONTAINER_LIST"] == "1"))
func nativeDockerContainerList() async throws {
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
    let prefix = "dockair-list-" + newID().prefix(10)
    func cleanup() async {
        for record in store.snapshot().containers.values {
            _ = try? await docker.run(["rm", record.id], timeout: .seconds(30))
            if let native = try? await runtime.container(record.runtimeName),
                native["configuration"]["labels"]["io.dockair.id"].string == record.id
            {
                try? await runtime.delete(record.runtimeName, force: true)
            }
        }
        await server.stop()
    }
    func names(_ args: [String]) async throws -> [String] {
        let result = try await docker.run(["ps"] + args + ["--format", "{{.Names}}"])
        try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        return String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map(String.init)
    }
    do {
        var created: [String] = []
        for index in 0..<3 {
            let name = prefix + "-\(index)"
            let result = try await docker.run([
                "create", "--pull=never", "--name", name, "--network", "none", "--memory", "256m", "--cpus", "1",
                "--label", "group=" + (index < 2 ? "chosen" : "other"), "alpine:3.22", "true",
            ])
            try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
            created.append(name)
            // Distinct milliseconds make this a recency, not a documented tie, test.
            try await Task.sleep(for: .milliseconds(3))
        }
        #expect(try await names([]).isEmpty)
        #expect(try await names(["--all"]) == Array(created.reversed()))
        #expect(try await names(["--latest"]) == [created[2]])
        #expect(try await names(["--last", "2"]) == [created[2], created[1]])
        #expect(try await names(["--last", "1", "--filter", "label=group=chosen"]) == [created[1]])
        let middle = try store.container(created[1])
        #expect(try await names(["--all", "--filter", "before=" + created[1]]) == [created[0]])
        #expect(try await names(["--all", "--filter", "since=" + String(middle.id.prefix(12))]) == [created[2]])
        #expect(
            try await names(["--all", "--filter", "before=" + created[2], "--filter", "since=" + created[0]]) == [
                created[1]
            ])
        #expect(
            try await names(["--all", "--filter", "before=" + created[1], "--filter", "since=" + middle.id]).isEmpty)
        #expect(
            try await names(["--last", "1", "--filter", "before=" + created[2], "--filter", "label=group=chosen"]) == [
                created[1]
            ])
        let legacy = await gateway.handle(
            try Request(method: "GET", uri: "/containers/json?all=1&before=" + created[1]))
        #expect(legacy.status == 200)
        #expect(try JSON.decode(legacy.body).array.map { $0["Id"].string } == [store.container(created[0]).id])
        for name in created {
            let record = try store.container(name)
            #expect(record.created.contains("."))
            #expect(try await runtime.container(record.runtimeName)["status"]["state"].string != "running")
            let removed = try await docker.run(["rm", name], timeout: .seconds(30))
            #expect(removed.code == 0, "\(String(decoding: removed.stderr, as: UTF8.self))")
        }
        #expect(store.snapshot().containers.isEmpty)
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}

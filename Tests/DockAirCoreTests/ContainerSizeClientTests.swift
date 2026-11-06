import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func containerSizeDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory + "/state")
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    let fixture = ContainerSizeFixture(store: store, runtime: runtime, gateway: gateway)
    let record = try await fixture.create("sized-client")
    await runtime.setContainerSize(record.runtimeName, 1000)
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let binary = try executablePath("docker")
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    environment["DOCKER_HOST"] = "unix://" + server.socket
    let docker = ProcessRunner(binary: binary, environment: environment)
    do {
        let plain = try await docker.run(["container", "inspect", record.name])
        #expect(plain.code == 0, "\(String(decoding: plain.stderr, as: UTF8.self))")
        let object = try #require(JSON.decode(plain.stdout).array.first)
        #expect(object.object["SizeRw"] == nil && object.object["SizeRootFs"] == nil)
        #expect(await runtime.containerSizeQueries.isEmpty)

        let inspect = try await docker.run([
            "inspect", "--type", "container", "--size", "--format", "{{.SizeRw}} {{.SizeRootFs}}", record.name,
        ])
        #expect(inspect.code == 0, "\(String(decoding: inspect.stderr, as: UTF8.self))")
        #expect(
            String(decoding: inspect.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                == "1000 1000")
        let list = try await docker.run([
            "ps", "--all", "--size", "--filter", "name=^/sized-client$", "--format", "{{json .}}",
        ])
        #expect(list.code == 0, "\(String(decoding: list.stderr, as: UTF8.self))")
        let row = try JSON.decode(list.stdout)
        #expect(row["Names"].string == record.name)
        #expect(row["Size"] == "1kB (virtual 1kB)")
        #expect(await runtime.containerSizeQueries == [record.runtimeName, record.runtimeName])
        let noSize = try await docker.run(["ps", "--all", "--no-trunc", "--format", "{{.ID}}"])
        #expect(noSize.code == 0)
        #expect(String(decoding: noSize.stdout, as: UTF8.self).contains(record.id))
        #expect(await runtime.containerSizeQueries.count == 2)
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

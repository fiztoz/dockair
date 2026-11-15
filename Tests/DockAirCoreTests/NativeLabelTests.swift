import Foundation
import Testing

@testable import DockAirCore

@Test func nativeLabelsKeepValuesWithEqualsAndOwnership() {
    let record = ContainerRecord(
        id: "owner-id", name: "labels", runtimeName: "labels", created: nowString(),
        config: [
            "Labels": [
                "com.docker.desktop.extension.api.version": ">= 0.2.2", "cmd": "docker run -e A=b", "empty": "",
                "io.dockair.id": "spoofed",
            ]
        ], platform: "", mounts: [])
    #expect(
        nativeLabels(record) == [
            "com.docker.desktop.extension.api.version": ">= 0.2.2", "cmd": "docker run -e A=b", "empty": "",
            "io.dockair.id": "owner-id",
        ])
}

/// Apple's flag parser refused label values containing `=` (Portainer's image carries
/// `com.docker.desktop.extension.api.version=>= 0.2.2`), which failed the create.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeLabelsWithEqualsReachApple() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let name = "dockair-labels-" + newID().prefix(10)
    do {
        let created = try await docker.run([
            "create", "--name", String(name), "--network", "none", "--label", "version=>= 0.2.2", "--label",
            "cmd=docker run -e A=b", "--label", "empty=", "alpine:3.22", "true",
        ])
        #expect(created.code == 0, "\(String(decoding: created.stderr, as: UTF8.self))")
        let labels = try await runtime.container(String(name))["configuration"]["labels"]
        #expect(labels["version"] == ">= 0.2.2" && labels["cmd"] == "docker run -e A=b" && labels["empty"] == "")
        #expect(try store.container(String(name)).id == labels["io.dockair.id"].string)
        #expect(try await docker.run(["start", "-a", String(name)]).code == 0)
        _ = try await docker.run(["rm", "-f", String(name)])
        await server.stop()
    } catch {
        _ = try? await docker.run(["rm", "-f", String(name)])
        await server.stop()
        throw error
    }
}

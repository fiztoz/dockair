import Foundation
import Testing

@testable import DockAirCore

/// Exercise Docker's real update JSON/defaults and HTTP response handling without a VM.
@Test(.enabled(if: (try? executablePath("node")) != nil && (try? executablePath("docker")) != nil))
func containerUpdateDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.holdProcess(ControlledProcess())
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let created = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=update-client",
            body: JSON.object([
                "Image": "alpine:3.22",
                "HostConfig": ["Memory": 268_435_456, "RestartPolicy": ["Name": "no"]],
            ]).data()))
    #expect(created.status == 201)
    #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/update-client/start")).status == 204)
    let before = try store.container("update-client")
    let native = try await runtime.container(before.runtimeName)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    do {
        let result = try await ProcessRunner(binary: executablePath("node"), environment: environment).run(
            [
                root + "/scripts/tests/fixtures/container-update-client.mjs", server.socket, "update-client",
                try executablePath("docker"),
            ], timeout: .seconds(15))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("container-update-client-ok"))
        let after = try store.container(before.id)
        #expect(after.runID == before.runID && after.observedStart == before.observedStart)
        #expect(after.restartCount == before.restartCount && after.manuallyStopped == before.manuallyStopped)
        #expect(try await runtime.container(before.runtimeName) == native)
        #expect(await runtime.startCount == 1)
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_TESTCONTAINERS"] == "1"))
func nativeTestcontainersRyuk() async throws {
    for mode in ["normal", "killed"] {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let runtime = try await NativeRuntime()
        let store = try Store(directory: directory + "/state")
        let gateway = Gateway(store: store, runtime: runtime)
        let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
        var environment = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("TESTCONTAINERS_") && $0.key != "DEBUG"
                && !$0.key.hasPrefix("RYUK_")
        }
        environment["DOCKER_HOST"] = "unix://" + server.socket
        environment["DOCKER_CONFIG"] = directory + "/docker-config"
        try privateDirectory(environment["DOCKER_CONFIG"]!)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().path
        let name = "dockair-ryuk-test-" + newID().prefix(10)
        func cleanup() async {
            await server.stop()
            for record in store.snapshot().containers.values {
                try? await runtime.delete(record.runtimeName, force: true)
            }
            for network in store.snapshot().networks.values { try? await runtime.deleteNetwork(network["Name"].string) }
        }
        do {
            let control = await gateway.handle(
                try Request(
                    method: "POST", uri: "/containers/create?name=\(name)-control",
                    body: try JSON.object([
                        "Image": "alpine:3.22", "Cmd": ["sleep", "300"],
                        "HostConfig": ["NetworkMode": "none"],
                    ]).data()))
            #expect(control.status == 201)
            let controlID = try JSON.decode(control.body)["Id"].string
            let (controlVolume, _) = try store.createVolume(name: String(name) + "-control-volume")
            let networkControl = await gateway.handle(
                try Request(
                    method: "POST", uri: "/networks/create",
                    body: JSON.object(["Name": .string(String(name) + "-control-network")]).data()))
            #expect(networkControl.status == 201)
            let controlNetworkID = try JSON.decode(networkControl.body)["Id"].string
            let result = try await ProcessRunner(binary: try executablePath("node"), environment: environment).run(
                [root + "/examples/testcontainers/verify-ryuk.mjs", String(name), mode], timeout: .seconds(180))
            let output = String(decoding: result.stdout, as: UTF8.self)
            guard let line = output.split(separator: "\n").first(where: { $0.hasPrefix("{\"ready\":") }) else {
                throw APIError(
                    500,
                    "Ryuk client \(mode) failed (\(result.code)): \(output) \(String(decoding: result.stderr, as: UTF8.self))"
                )
            }
            let proof = try JSON.decode(Data(line.utf8))
            try #require(result.code == (mode == "normal" ? 0 : 137))
            let exited = ContinuousClock.now
            let deadline = ContinuousClock.now.advanced(by: .seconds(45))
            while ContinuousClock.now < deadline {
                let snapshot = store.snapshot()
                if snapshot.containers.count == 1 && snapshot.volumes.count == 1 && snapshot.networks.count == 1 {
                    break
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            let snapshot = store.snapshot()
            try #require(Set(snapshot.containers.keys) == [controlID])
            try #require(Set(snapshot.volumes.keys) == [controlVolume["Name"].string])
            try #require(Set(snapshot.networks.keys) == [controlNetworkID])
            let native = try await runtime.containers()
            try #require(
                !native.contains { $0["configuration"]["labels"]["org.testcontainers.session-id"] == proof["session"] })
            try #require(native.contains { $0["configuration"]["labels"]["io.dockair.id"].string == controlID })
            print(
                "Node defaults, \(mode) exit: HTTP 200 at \(proof["host"].string):\(proof["port"].int), "
                    + "Ryuk removed session containers, network and volume in \(exited.duration(to: .now)). "
                    + "Unrelated controls survived.")
            await cleanup()
        } catch {
            await cleanup()
            throw error
        }
    }
}

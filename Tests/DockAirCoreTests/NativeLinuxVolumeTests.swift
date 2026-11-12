import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeDockerLinuxVolumes() async throws {
    let directory = try temporaryDirectory()
    var retainDirectory = false
    defer {
        if retainDirectory {
            print("native-linux-volumes: cleanup incomplete; retained " + directory)
        } else {
            try? FileManager.default.removeItem(atPath: directory)
        }
    }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    var server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let name = "dockair-linux-volume-" + newID().prefix(10)
    let volume = String(name) + "-data"
    func command(_ args: [String], success: Bool = true) async throws -> String {
        let result = try await docker.run(args, timeout: .seconds(60))
        let output = String(decoding: result.stdout + result.stderr, as: UTF8.self)
        try #require(success ? result.code == 0 : result.code != 0, "\(args): \(output)")
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func cleanup() async {
        await server.stop()
        let cleanupGateway = Gateway(store: store, runtime: runtime)
        for record in store.snapshot().containers.values {
            do {
                _ = try await cleanupGateway.deleteContainer(
                    Request(method: "DELETE", uri: "/containers/\(record.id)?force=true"), ref: record.id)
            } catch {
                retainDirectory = true
                Issue.record("owned volume-test container cleanup refused; preserving its backing files")
            }
        }
        for name in store.snapshot().volumes.keys {
            do { try store.removeVolume(name) } catch {
                retainDirectory = true
                Issue.record("owned test-volume cleanup refused; preserving its backing files")
            }
        }
    }
    do {
        _ = try await command(["volume", "create", "--opt", "type=ext4", "--opt", "size=64M", volume])
        _ = try await command([
            "run", "-d", "--name", String(name), "--network", "none", "--memory", "256m", "--cpus", "1",
            "-v", volume + ":/data", "alpine:3.22", "sleep", "300",
        ])
        #expect(try store.container(String(name)).mounts.first?.filesystem == "ext4")
        _ = try await command([
            "exec", String(name), "sh", "-c",
            "test -z \"$(ls -A /data)\" && printf persistent > /data/proof && chown 123:456 /data/proof && chmod 600 /data/proof",
        ])
        #expect(try await command(["exec", "--user", "123:456", String(name), "cat", "/data/proof"]) == "persistent")
        // Restart the gateway while the disk remains attached to its VM.
        await server.stop()
        server = try await GatewayServer.start(
            gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
        #expect(
            try await command(["exec", String(name), "stat", "-c", "%u:%g:%a", "/data/proof"]) == "123:456:600")
        _ = try await command(["stop", "--time", "1", String(name)])
        _ = try await command(
            [
                "create", "--name", String(name) + "-conflict", "-v", volume + ":/data", "alpine:3.22", "true",
            ], success: false)
        #expect(store.snapshot().containers.count == 1)
        _ = try await command(["rm", String(name)])
        let persisted = try await command([
            "run", "--rm", "--name", String(name) + "-reader", "--network", "none", "--memory", "256m",
            "--cpus", "1", "-v", volume + ":/data:ro", "alpine:3.22", "sh", "-c",
            "test \"$(stat -c '%u:%g:%a' /data/proof)\" = 123:456:600 && ! touch /data/new 2>/dev/null && cat /data/proof",
        ])
        #expect(persisted == "persistent")
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !store.snapshot().containers.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(store.snapshot().containers.isEmpty)
        _ = try await command(["volume", "rm", volume])
        #expect(store.snapshot().volumes.isEmpty)
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}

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
        // A second container may reference the disk, but cannot run while the first one does.
        let second = String(name) + "-second"
        _ = try await command([
            "create", "--name", second, "--network", "none", "--memory", "256m", "--cpus", "1", "-v",
            volume + ":/data", "alpine:3.22", "cat", "/data/proof",
        ])
        _ = try await command(["start", second], success: false)
        _ = try await command(["stop", "--time", "1", String(name)])
        #expect(try await command(["start", "-a", second]) == "persistent")
        _ = try await command(["rm", "-f", second])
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

/// A named volume created without options, as Compose creates `db_data`, becomes
/// ext4 at PostgreSQL's image-declared data path, so its initializer can chown it.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeAutomaticDatabaseVolume() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    try await ensureNativeImage(runtime, "postgres:17.6-alpine")
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let name = "dockair-auto-volume-" + newID().prefix(10)
    let volume = String(name) + "-data"
    func command(_ args: [String], success: Bool = true) async throws -> String {
        let result = try await docker.run(args, timeout: .seconds(120))
        let output = String(decoding: result.stdout + result.stderr, as: UTF8.self)
        try #require(success ? result.code == 0 : result.code != 0, "\(args): \(output)")
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    do {
        _ = try await command(["volume", "create", volume])
        _ = try await command([
            "run", "-d", "--name", String(name), "--network", "none", "--memory", "512m", "--cpus", "1",
            "-e", "POSTGRES_PASSWORD=local-dev", "-v", volume + ":/var/lib/postgresql/data", "postgres:17.6-alpine",
        ])
        #expect(
            try await command(["volume", "inspect", "-f", "{{json .Options}}", volume])
                == #"{"size":"64G","type":"ext4"}"#)
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        var ready = false
        while !ready && ContinuousClock.now < deadline {
            let probe = try await docker.run(
                ["exec", String(name), "pg_isready", "-U", "postgres"], timeout: .seconds(20))
            ready = probe.code == 0
            if !ready { try await Task.sleep(for: .seconds(1)) }
        }
        let logs = ready ? "" : (try await command(["logs", String(name)]))
        #expect(ready, "\(logs)")
        #expect(
            try await command(["exec", String(name), "stat", "-c", "%U:%a", "/var/lib/postgresql/data"])
                == "postgres:700")
        _ = try await command(["rm", "-f", String(name)])
        _ = try await command(["volume", "rm", volume])
        await server.stop()
    } catch {
        _ = try? await docker.run(["rm", "-f", String(name)])
        _ = try? await docker.run(["volume", "rm", volume])
        await server.stop()
        throw error
    }
}

/// Moby copies the image's content and the directory's owner into a new volume. Read from
/// the created container's root filesystem on the host, before its first start.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeVolumeCopyUp() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    try await ensureNativeImage(runtime, "postgres:17.6-alpine")
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let volume = "dockair-copy-up-" + newID().prefix(10)
    func command(_ args: [String]) async throws -> String {
        let result = try await docker.run(args, timeout: .seconds(120))
        try #require(result.code == 0, "\(args): \(String(decoding: result.stdout + result.stderr, as: UTF8.self))")
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    do {
        // An anonymous volume over a populated image directory shows its files.
        #expect(
            try await command([
                "run", "--rm", "--network", "none", "-v", "/etc/apk", "alpine:3.22", "test", "-s",
                "/etc/apk/repositories",
            ]).isEmpty)
        // A named volume at PostgreSQL's data path keeps the image directory's owner and mode.
        #expect(
            try await command([
                "run", "--rm", "--network", "none", "-v", String(volume) + ":/var/lib/postgresql/data", "--entrypoint",
                "stat", "postgres:17.6-alpine", "-c", "%U %a", "/var/lib/postgresql/data",
            ]) == "postgres 1777")
        _ = try await command(["volume", "rm", String(volume)])
        await server.stop()
    } catch {
        _ = try? await docker.run(["volume", "rm", String(volume)])
        await server.stop()
        throw error
    }
}

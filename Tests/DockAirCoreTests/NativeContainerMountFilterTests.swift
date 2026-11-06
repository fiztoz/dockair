import Foundation
import Testing

@testable import DockAirCore

/// Explicit opt-in: two never-started records and one private host-shared volume.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_CONTAINER_MOUNT_FILTERS"] == "1"))
func nativeDockerContainerMountFilters() async throws {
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
    let bindDirectory = directory + "/bind space"
    try privateDirectory(bindDirectory)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    environment["DOCKER_HOST"] = "unix://" + server.socket
    let docker = ProcessRunner(binary: binary, environment: environment)
    let mountedName = "dockair-mounted-" + newID().prefix(12)
    let controlName = "dockair-unmounted-" + newID().prefix(12)
    let volumeName = "dockair-filter-volume-" + newID().prefix(12)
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
        if store.snapshot().volumes[String(volumeName)] != nil {
            _ = try? await docker.run(["volume", "rm", String(volumeName)])
        }
        await server.stop()
    }
    do {
        let volume = try await docker.run(["volume", "create", String(volumeName)])
        try #require(volume.code == 0, "\(String(decoding: volume.stderr, as: UTF8.self))")
        for name in [mountedName, controlName] {
            var args = [
                "create", "--pull=never", "--name", String(name), "--network", "none", "--memory", "256m", "--cpus",
                "1",
            ]
            if name == mountedName {
                args += [
                    "--mount", "type=volume,src=\(volumeName),dst=/data,readonly", "--mount",
                    "type=bind,src=\(bindDirectory),dst=/workspace,readonly",
                ]
            }
            let created = try await docker.run(args + ["alpine:3.22", "true"], timeout: .seconds(30))
            try #require(created.code == 0, "\(String(decoding: created.stderr, as: UTF8.self))")
        }
        let record = try store.container(String(mountedName))
        let bindSource = try #require(record.mounts.first { $0.type == "bind" }?.source)
        let volumeSource = try #require(record.mounts.first { $0.type == "volume" }?.source)
        for value in [String(volumeName), bindSource, "/data", "/workspace"] {
            #expect(try await names(["--all", "--filter", "volume=" + value]) == [String(mountedName)])
        }
        for value in [volumeSource, bindSource + "/.", String(volumeName.dropLast()), "/work"] {
            #expect(try await names(["--all", "--filter", "volume=" + value]).isEmpty)
        }
        #expect(try await names(["--filter", "volume=" + String(volumeName)]).isEmpty)
        #expect(
            try await names(["--filter", "status=created", "--filter", "volume=" + String(volumeName)]) == [
                String(mountedName)
            ])
        #expect(try await names(["--last", "1", "--filter", "volume=" + String(volumeName)]) == [String(mountedName)])
        for record in store.snapshot().containers.values {
            #expect(try await runtime.container(record.runtimeName)["status"]["state"] == "stopped")
            #expect(record.observedStart == nil)
        }
        let removed = try await docker.run(["rm", String(mountedName), String(controlName)], timeout: .seconds(30))
        #expect(removed.code == 0 && store.snapshot().containers.isEmpty)
        let removedVolume = try await docker.run(["volume", "rm", String(volumeName)])
        #expect(removedVolume.code == 0 && store.snapshot().volumes.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: volumeSource))
        #expect(FileManager.default.fileExists(atPath: bindSource))
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}

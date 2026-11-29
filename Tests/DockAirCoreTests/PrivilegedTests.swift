import Foundation
import Testing

@testable import DockAirCore

@Test func privilegedContainersGetEveryCapabilityInTheirVM() throws {
    #expect(nativeCapabilities(["Privileged": true, "CapAdd": ["NET_ADMIN"], "CapDrop": ["CHOWN"]]) == (["ALL"], []))
    #expect(nativeCapabilities(["CapAdd": ["NET_ADMIN"], "CapDrop": ["CHOWN"]]) == (["NET_ADMIN"], ["CHOWN"]))
    try validateCreate(["Image": "alpine:3.22", "HostConfig": ["Privileged": true]])
    // Like Moby, privileged drops the read-only and masked /proc paths; others keep Apple's defaults.
    #expect(nativeProcPaths(["Privileged": true]) == ([], []))
    #expect(nativeProcPaths(["CapAdd": ["SYS_ADMIN"]]) == (nil, nil))
}

/// Testcontainers for Java starts Ryuk with `--privileged` by default.
@Test(.enabled(if: (try? executablePath("docker")) != nil))
func privilegedDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: FixtureRuntime()), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    do {
        let created = try await docker.run(["create", "--name", "ryuk", "--privileged", "alpine:3.22", "true"])
        #expect(created.code == 0, "\(String(decoding: created.stderr, as: UTF8.self))")
        let inspect = try await docker.run(["inspect", "-f", "{{.HostConfig.Privileged}}", "ryuk"])
        #expect(String(decoding: inspect.stdout, as: UTF8.self) == "true\n")
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativePrivilegedContainer() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    @Sendable func cleanup() async {
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
    }
    do {
        let script = "grep CapEff /proc/self/status; mount -t tmpfs proof /mnt && echo mount-ok"
        let privileged = try await docker.run(
            ["run", "--rm", "--privileged", "--cap-drop", "ALL", "alpine:3.22", "sh", "-c", script],
            timeout: .seconds(120))
        let output = String(decoding: privileged.stdout + privileged.stderr, as: UTF8.self)
        #expect(
            privileged.code == 0 && output.contains("CapEff:\t000001ffffffffff") && output.contains("mount-ok"),
            "\(output)")
        let ordinary = try await docker.run(["run", "--rm", "alpine:3.22", "sh", "-c", script], timeout: .seconds(120))
        #expect(!String(decoding: ordinary.stdout, as: UTF8.self).contains("mount-ok"))
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}

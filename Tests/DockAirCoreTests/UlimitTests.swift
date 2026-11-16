import Foundation
import Testing

@testable import DockAirCore

@Test func ulimitsBecomeAppleRlimitFlags() throws {
    #expect(
        try nativeUlimits([
            "Ulimits": [
                ["Name": "nofile", "Soft": 262_144, "Hard": 262_144], ["Name": "nproc", "Soft": -1, "Hard": -1],
                ["Name": "core", "Soft": 0, "Hard": -1],
            ]
        ]) == ["nofile=262144:262144", "nproc=unlimited:unlimited", "core=0:unlimited"])
    #expect(try nativeUlimits([:]).isEmpty)
    for (ulimits, status) in [
        (["Name": "as", "Soft": 1, "Hard": 1], 501), (["Name": "nofile", "Soft": 2, "Hard": 1], 400),
        (["Name": "nofile", "Soft": -1, "Hard": 1], 400), (["Name": "", "Soft": 1, "Hard": 1], 400),
        (["Name": "nofile", "Soft": -2, "Hard": 1], 400),
    ] as [(JSON, Int)] {
        #expect(throws: APIError.self, "\(ulimits)") { try nativeUlimits(["Ulimits": [ulimits]]) }
        do { _ = try nativeUlimits(["Ulimits": [ulimits]]) } catch let error as APIError {
            #expect(error.status == status, "\(ulimits)")
        }
    }
    #expect(throws: APIError.self) {
        try nativeUlimits([
            "Ulimits": [["Name": "nofile", "Soft": 1, "Hard": 1], ["Name": "nofile", "Soft": 2, "Hard": 2]]
        ])
    }
}

/// Plausible Community Edition sets `ulimits: nofile` on ClickHouse, which DockAir refused.
@Test(.enabled(if: (try? executablePath("docker")) != nil))
func ulimitDockerClient() async throws {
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
        let created = try await docker.run([
            "create", "--name", "limits", "--ulimit", "nofile=1024:2048", "--ulimit", "nproc=-1", "alpine:3.22", "true",
        ])
        #expect(created.code == 0, "\(String(decoding: created.stderr, as: UTF8.self))")
        #expect(
            try nativeUlimits(store.snapshot().containers.values.first!.config["HostConfig"])
                == ["nofile=1024:2048", "nproc=unlimited:unlimited"])
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeUlimits() async throws {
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
        let result = try await docker.run(
            ["run", "--rm", "--ulimit", "nofile=4096:8192", "alpine:3.22", "sh", "-c", "ulimit -Sn; ulimit -Hn"],
            timeout: .seconds(120))
        #expect(
            String(decoding: result.stdout, as: UTF8.self) == "4096\n8192\n",
            "\(String(decoding: result.stderr, as: UTF8.self))")
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}

import Foundation
import Testing

@testable import DockAirCore

/// Compose sends a listed but unset variable as a bare `NAME` (Plausible lists two dozen).
/// Moby unsets it: `merge` skips the image's value and `ReplaceOrAppendEnvValues` drops it.
@Test func bareEnvironmentNamesUnsetLikeMoby() throws {
    try validateEnvironment(["A=1", "B"], workingDirectory: "")
    for entry in ["", "=value", "A\0B"] {
        #expect(throws: APIError.self, "\(entry)") { try validateEnvironment([entry], workingDirectory: "") }
    }
    var config: JSON = ["Env": ["B", "C=3"]]
    mergeImageConfig(&config, image: ["Env": ["A=1", "B=2"]])
    #expect(config["Env"].strings == ["A=1", "C=3", "B"])
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func bareEnvironmentDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: FixtureRuntime()), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("DOCKER_") && $0.key != "DOCKAIR_UNSET_PROOF"
    }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    do {
        // The CLI sends `-e NAME` bare when NAME is not set in its own environment.
        let created = try await docker.run([
            "create", "-e", "DOCKAIR_UNSET_PROOF", "-e", "SET=1", "alpine:3.22", "true",
        ])
        #expect(created.code == 0, "\(String(decoding: created.stderr, as: UTF8.self))")
        let env = store.snapshot().containers.values.first?.config["Env"].strings ?? []
        #expect(env.contains("DOCKAIR_UNSET_PROOF") && env.contains("SET=1"), "\(env)")
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

/// The gateway's own environment must never fill in a bare name, at create or in exec.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeBareEnvironmentIsUnset() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    setenv("DOCKAIR_HOST_SECRET", "leaked", 1)
    defer { unsetenv("DOCKAIR_HOST_SECRET") }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("DOCKER_") && $0.key != "DOCKAIR_HOST_SECRET"
    }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let name = "dockair-bare-env-" + newID().prefix(10)
    @Sendable func cleanup() async {
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
    }
    do {
        let script = #"echo "${DOCKAIR_HOST_SECRET-unset} ${KEPT-unset}"; sleep 60"#
        let started = try await docker.run(
            [
                "run", "-d", "--name", String(name), "-e", "DOCKAIR_HOST_SECRET", "-e", "KEPT=yes", "alpine:3.22", "sh",
                "-c", script,
            ], timeout: .seconds(120))
        #expect(started.code == 0, "\(String(decoding: started.stderr, as: UTF8.self))")
        try await eventually { (try? await docker.run(["logs", String(name)]).stdout.isEmpty) == false }
        #expect(String(decoding: try await docker.run(["logs", String(name)]).stdout, as: UTF8.self) == "unset yes\n")
        let exec = try await docker.run([
            "exec", "-e", "KEPT", "-e", "DOCKAIR_HOST_SECRET", String(name), "sh", "-c",
            #"echo "${DOCKAIR_HOST_SECRET-unset} ${KEPT-unset}""#,
        ])
        #expect(String(decoding: exec.stdout, as: UTF8.self) == "unset unset\n")
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}

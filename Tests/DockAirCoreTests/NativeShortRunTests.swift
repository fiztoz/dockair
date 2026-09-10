import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeExitObservationSurvivesDelayedConsumer() async throws {
    let runtime = try await NativeRuntime()
    try await runtime.pull("alpine:3.22", platform: "linux/arm64")
    let name = "dockair-late-wait-" + newID().prefix(10)
    let record = ContainerRecord(
        id: newID(), name: String(name), runtimeName: String(name), created: nowString(),
        config: [
            "Image": "alpine:3.22", "Cmd": ["sh", "-c", "exit 37"],
            "HostConfig": ["Memory": 268_435_456, "NanoCpus": 1_000_000_000],
        ], platform: "linux/arm64", mounts: [])
    do {
        try await runtime.create(record, network: "none")
        let process = try await runtime.start(record.runtimeName)
        // Model a delayed gateway consumer (inspection, resize or metadata fsync).
        // Waiting starts only once Apple's runtime client has been torn down.
        try await withTimeout(.seconds(10)) {
            while try await containerState(runtime.container(record.runtimeName)) == "running" {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        #expect(try await process.wait() == 37)
        #expect(try await process.wait() == 37)
        try await runtime.delete(record.runtimeName, force: true)
    } catch {
        try? await runtime.delete(record.runtimeName, force: true)
        throw error
    }
}

/// Extra load for the native timing investigation: four independent gateways,
/// each observing twelve guests that exit immediately with distinct statuses.
@Test(
    .enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil),
    .enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_STRESS"] == "1"),
    arguments: 0..<4)
func nativeConcurrentShortRuns(worker: Int) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    try await runtime.pull("alpine:3.22", platform: "linux/arm64")
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let name = "dockair-short-" + newID().prefix(10)

    @Sendable func call(_ arguments: [String]) async throws -> String {
        let result = try await docker.run(arguments, timeout: .seconds(30))
        guard result.code == 0 else {
            throw APIError(
                500,
                "docker \(arguments.joined(separator: " ")) returned \(result.code): \(String(decoding: result.stdout + result.stderr, as: UTF8.self))"
            )
        }
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    @Sendable func cleanup() async {
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
    }
    do {
        for iteration in 0..<12 {
            let code = [0, 7, 23][iteration % 3]
            let marker = "worker-\(worker)-run-\(iteration)"
            _ = try await call([
                "run", "-d", "--name", String(name), "--network", "none", "--memory", "256m", "--cpus", "1",
                "alpine:3.22", "sh", "-c", "echo \(marker); exit \(code)",
            ])
            #expect(try await call(["wait", String(name)]) == String(code))
            #expect(
                try await call(["inspect", "-f", "{{.State.Status}} {{.State.ExitCode}}", String(name)])
                    == "exited \(code)")
            #expect(try await call(["logs", String(name)]) == marker)
            _ = try await call(["rm", String(name)])
        }
        await cleanup()
    } catch {
        let observations = await gateway.observedExits
        for record in store.snapshot().containers.values {
            let native = try? await runtime.container(record.runtimeName)
            let diagnostic: JSON = [
                "name": .string(record.name), "nativeStatus": native?["status"] ?? .null,
                "observedStart": record.observedStart.map(JSON.string) ?? .null,
                "savedExit": record.exitCode.map { .integer(Int64($0)) } ?? .null,
                "observationFailure": record.runID.flatMap { observations.failure($0) }.map(JSON.string) ?? .null,
            ]
            if let data = try? diagnostic.data() { FileHandle.standardError.write(data + Data("\n".utf8)) }
        }
        await cleanup()
        throw error
    }
}

import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeDockerCommitRoundTrip() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let suffix = String(newID().prefix(10))
    let source = "dockair-commit-" + suffix
    let image = "dockair-test/commit-" + suffix + ":v1"
    var untagged = ""
    func output(_ result: CommandResult) -> String { String(decoding: result.stdout, as: UTF8.self) }
    func cleanup() async {
        for name in [source, source + "-check", source + "-dangling"] {
            _ = try? await docker.run(["rm", "-f", name], timeout: .seconds(30))
        }
        for reference in [image, untagged] where !reference.isEmpty {
            _ = try? await docker.run(["rmi", reference], timeout: .seconds(30))
        }
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
    }
    do {
        let run = try await docker.run(
            [
                "run", "--name", source, "--network", "none", "alpine:3.22", "sh", "-c",
                "echo committed > /marker",
            ], timeout: .seconds(60))
        #expect(run.code == 0, "\(String(decoding: run.stderr, as: UTF8.self))")
        let commit = try await docker.run(
            [
                "commit", "--change", #"CMD ["cat", "/marker"]"#, "--change", "ENV COMMITTED=1",
                "--message", "native test", source, image,
            ], timeout: .seconds(180))
        #expect(commit.code == 0, "\(String(decoding: commit.stderr, as: UTF8.self))")
        #expect(output(commit).hasPrefix("sha256:"))
        let check = try await docker.run(
            ["run", "--name", source + "-check", "--network", "none", image], timeout: .seconds(60))
        #expect(output(check) == "committed\n", "\(String(decoding: check.stderr, as: UTF8.self))")
        let env = try await docker.run(
            ["image", "inspect", "--format", "{{json .Config.Env}}", image], timeout: .seconds(30))
        #expect(output(env).contains("COMMITTED=1"))

        // Apple's loader must accept the digest-only name used for untagged commits.
        let dangling = try await docker.run(["commit", source], timeout: .seconds(180))
        #expect(dangling.code == 0, "\(String(decoding: dangling.stderr, as: UTF8.self))")
        let listed = try await docker.run(
            ["images", "--filter", "dangling=true", "--format", "{{.Repository}}@{{.Tag}} {{.ID}}"],
            timeout: .seconds(30))
        let line = output(listed).split(separator: "\n").first { $0.contains(untaggedCommitRepository) }
        // Docker lists digest-only names as `<none>` tags; remove by image ID.
        untagged = line.map { String($0.split(separator: " ")[1]) } ?? ""
        #expect(line != nil, "\(output(listed))")
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}

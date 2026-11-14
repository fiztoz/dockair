import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeDockerImportRoundTrip() async throws {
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
    let source = "dockair-import-" + suffix
    let image = "dockair-test/import-" + suffix + ":v1"
    let tarball = directory + "/rootfs.tar"
    var untagged = ""
    func output(_ result: CommandResult) -> String { String(decoding: result.stdout, as: UTF8.self) }
    func cleanup() async {
        for name in [source, source + "-check"] {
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
                "echo exported > /marker",
            ], timeout: .seconds(60))
        #expect(run.code == 0, "\(String(decoding: run.stderr, as: UTF8.self))")
        let export = try await docker.run(["export", "--output", tarball, source], timeout: .seconds(120))
        #expect(export.code == 0, "\(String(decoding: export.stderr, as: UTF8.self))")

        let imported = try await docker.run(
            [
                "import", "--change", #"CMD ["/bin/cat", "/marker"]"#, "--change", "ENV IMPORTED=1",
                "--change", "LABEL imported=true", "--message", "native import", tarball, image,
            ], timeout: .seconds(180))
        #expect(imported.code == 0, "\(String(decoding: imported.stderr, as: UTF8.self))")
        #expect(output(imported).hasPrefix("sha256:"))

        // The imported root filesystem boots with only the configuration the changes gave it.
        let check = try await docker.run(
            ["run", "--name", source + "-check", "--network", "none", image], timeout: .seconds(60))
        #expect(output(check) == "exported\n", "\(String(decoding: check.stderr, as: UTF8.self))")
        let inspect = try await docker.run(
            [
                "image", "inspect", "--format",
                "{{json .Config.Env}} {{json .Config.Cmd}} {{json .Config.Labels}} {{.Architecture}} {{.Os}}",
                image,
            ], timeout: .seconds(30))
        #expect(
            output(inspect).trimmingCharacters(in: .whitespacesAndNewlines)
                == #"["IMPORTED=1"] ["/bin/cat","/marker"] {"imported":"true"} arm64 linux"#,
            "\(output(inspect))")
        let history = try await docker.run(
            ["history", "--no-trunc", "--format", "{{.CreatedBy}}|{{.Comment}}", image], timeout: .seconds(30))
        #expect(
            output(history).trimmingCharacters(in: .whitespacesAndNewlines) == "|native import", "\(output(history))")

        // The digest-only name Apple's loader receives for an untagged import.
        let plain = try await docker.run(["import", tarball], timeout: .seconds(180))
        #expect(plain.code == 0, "\(String(decoding: plain.stderr, as: UTF8.self))")
        untagged = output(plain).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(untagged.hasPrefix("sha256:"))
        let listed = try await docker.run(
            ["images", "--filter", "dangling=true", "--no-trunc", "--format", "{{.ID}}"], timeout: .seconds(30))
        #expect(output(listed).split(separator: "\n").contains { String($0) == untagged }, "\(output(listed))")
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}

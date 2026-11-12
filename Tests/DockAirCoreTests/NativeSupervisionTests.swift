import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeSupervisionAndCompose() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(
        store: store, runtime: runtime, containerBinary: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"]!)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_BUILDKIT"] = "0"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    // Keep credentials isolated while retaining the user's Compose installation.
    let originalConfig =
        ProcessInfo.processInfo.environment["DOCKER_CONFIG"]
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".docker").path
    let cliConfig = (try? JSON.decode(Data(contentsOf: URL(fileURLWithPath: originalConfig + "/config.json")))) ?? [:]
    let pluginConfig: JSON = [
        "cliPluginsExtraDirs": .strings([originalConfig + "/cli-plugins"] + cliConfig["cliPluginsExtraDirs"].strings)
    ]
    try pluginConfig.data().write(to: URL(fileURLWithPath: environment["DOCKER_CONFIG"]! + "/config.json"))
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let suffix = String(newID().prefix(8))
    let project = "dockair-supervision-" + suffix
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let compose = [
        "compose", "--project-name", project, "--file",
        root.appendingPathComponent("examples/compose-dockair/compose.yaml").path,
    ]
    let restartName = project + "-retry"
    let healthName = project + "-health"
    let tag = "dockair-health:" + suffix
    let buildEnabled = ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILD"] == "1"
    @Sendable func call(_ args: [String], code: Int32 = 0) async throws -> String {
        FileHandle.standardError.write(Data("Checking docker \(args.joined(separator: " "))\n".utf8))
        let result = try await docker.run(args, timeout: .seconds(180))
        guard result.code == code else {
            throw APIError(
                500,
                "docker \(args.joined(separator: " ")) returned \(result.code): \(String(decoding: result.stdout + result.stderr, as: UTF8.self))"
            )
        }
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    @Sendable func cleanup() async {
        _ = try? await docker.run(compose + ["down", "--volumes", "--timeout", "1"], timeout: .seconds(30))
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
        // The no-build lifecycle check must not invoke shared-store image cleanup.
        if buildEnabled { try? await runtime.deleteImage(tag) }
        await server.stop()
    }
    do {
        _ = try await call(["compose", "version"])
        _ = try await call(compose + ["up", "--detach", "--wait", "--wait-timeout", "45"])
        let original = try await call(compose + ["ps", "--quiet"])
        #expect(try await call(compose + ["exec", "-T", "reader", "cat", "/data/ready"]) == "shared-ready")
        #expect(try await call(compose + ["ps", "--format", "json"]).contains("healthy"))
        _ = try await call(compose + ["up", "--detach", "--wait", "--wait-timeout", "45"])
        #expect(try await call(compose + ["ps", "--quiet"]) == original)
        _ = try await call(compose + ["stop", "--timeout", "1"])
        _ = try await call(compose + ["start", "--wait", "--wait-timeout", "45"])
        #expect(try await call(compose + ["exec", "-T", "reader", "cat", "/data/ready"]) == "shared-ready")
        _ = try await call(compose + ["down", "--volumes", "--timeout", "1"])
        #expect(store.snapshot().containers.isEmpty && store.snapshot().volumes.isEmpty)

        _ = try await call([
            "run", "-d", "--name", restartName, "--network", "none", "--memory", "256m", "--cpus", "1", "--restart",
            "on-failure:2", "alpine:3.22", "sh", "-c", "sleep 0.2; exit 7",
        ])
        #expect(try await call(["wait", restartName]) == "7")
        #expect(
            try await call(["inspect", "-f", "{{.RestartCount}} {{.State.Status}} {{.State.ExitCode}}", restartName])
                == "2 exited 7")
        _ = try await call(["rm", restartName])

        _ = try await call([
            "run", "-d", "--name", healthName, "--network", "none", "--memory", "256m", "--cpus", "1", "--health-cmd",
            "test -f /tmp/healthy", "--health-interval", "100ms", "--health-timeout", "1s", "--health-retries", "1",
            "alpine:3.22", "sleep", "300",
        ])
        @Sendable func waitForHealth(_ expected: String) async throws {
            for _ in 0..<100 {
                if try await call(["inspect", "-f", "{{.State.Health.Status}}", healthName]) == expected { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw APIError(500, "health did not become \(expected)")
        }
        try await waitForHealth("unhealthy")
        _ = try await call(["exec", healthName, "touch", "/tmp/healthy"])
        try await waitForHealth("healthy")
        let timeoutProbe = try #require(
            HealthOptions(["Healthcheck": ["Test": ["CMD", "sleep", "30"], "Timeout": 100_000_000]]))
        let timedOut = try await runHealthProbe(runtime: runtime, name: healthName, options: timeoutProbe)
        #expect(timedOut["ExitCode"].int == -1 && timedOut["Output"].string.contains("timeout"))
        #expect(try await call(["inspect", "-f", "{{.State.Running}}", healthName]) == "true")
        let healthyNames = try await call(["ps", "--filter", "health=healthy", "--format", "{{.Names}}"])
        let healthDiagnostic = try await call(["inspect", "-f", "{{json .State.Health}}", healthName])
        #expect(healthyNames == healthName, "Health at the filtered-list check: \(healthDiagnostic)")
        _ = try await call(["rm", "-f", healthName])

        if buildEnabled {
            let context = directory + "/build"
            try privateDirectory(context)
            try Data(
                "FROM alpine:3.22\nHEALTHCHECK --interval=100ms --timeout=1s --retries=1 CMD test -f /tmp/healthy\nCMD [\"sleep\", \"300\"]\n"
                    .utf8
            ).write(to: URL(fileURLWithPath: context + "/Dockerfile"))
            _ = try await call(["build", "-t", tag, context])
            #expect(
                try await call(["image", "inspect", "-f", "{{json .Config.Healthcheck.Test}}", tag]).contains(
                    "CMD-SHELL"))
            _ = try await call([
                "run", "-d", "--name", healthName, "--network", "none", "--memory", "256m", "--cpus", "1", tag,
            ])
            try await waitForHealth("unhealthy")
            _ = try await call(["exec", healthName, "touch", "/tmp/healthy"])
            try await waitForHealth("healthy")
            _ = try await call(["rm", "-f", healthName])
            _ = try await call([
                "run", "-d", "--name", healthName, "--network", "none", "--memory", "256m", "--cpus", "1",
                "--no-healthcheck", tag,
            ])
            #expect(try await call(["inspect", "-f", "{{json .State.Health}}", healthName]) == "null")
            _ = try await call(["rm", "-f", healthName])
        }
        await cleanup()
    } catch {
        for record in store.snapshot().containers.values {
            let result = try? await docker.run(
                ["inspect", "-f", "{{.Name}} {{json .State.Health}}", record.id], timeout: .seconds(5))
            if let result { FileHandle.standardError.write(result.stdout + result.stderr) }
        }
        await cleanup()
        throw error
    }
}

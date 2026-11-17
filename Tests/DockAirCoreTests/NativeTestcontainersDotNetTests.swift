import Foundation
import Testing

@testable import DockAirCore

/// Runs the locked Testcontainers for .NET example against a private gateway with default Ryuk,
/// then verifies that Ryuk removes the deliberately abandoned container, network and volume.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_TESTCONTAINERS"] == "1"))
func nativeTestcontainersDotNet() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    let project = root + "/examples/testcontainers-dotnet/TestcontainersSmoke.csproj"
    let dotnet = try executablePath("dotnet")
    let runtime = try await NativeRuntime()
    let baseline = Set(try await runtime.containers().map { $0["configuration"]["id"].string })
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("TESTCONTAINERS_")
    }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    // Testcontainers also reads ~/.testcontainers.properties; keep user preferences out of this run.
    environment["HOME"] = directory + "/home"
    environment["DOTNET_CLI_HOME"] = directory + "/home"
    environment["DOTNET_CLI_TELEMETRY_OPTOUT"] = "1"
    environment["DOTNET_SKIP_FIRST_TIME_EXPERIENCE"] = "1"
    environment["DOTNET_GENERATE_ASPNET_CERTIFICATE"] = "false"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    try privateDirectory(environment["HOME"]!)
    @Sendable func cleanup() async {
        for record in store.snapshot().containers.values {
            // Refuse a pre-existing name or a resource whose native ownership has changed.
            guard !baseline.contains(record.runtimeName),
                let native = try? await runtime.container(record.runtimeName),
                native["configuration"]["labels"]["io.dockair.id"].string == record.id
            else { continue }
            _ = await gateway.handle(
                try! Request(method: "DELETE", uri: "/containers/\(record.id)?force=1&v=1"))
        }
        for id in store.snapshot().networks.keys {
            _ = await gateway.handle(try! Request(method: "DELETE", uri: "/networks/\(id)"))
        }
        for name in store.snapshot().volumes.keys {
            _ = await gateway.handle(try! Request(method: "DELETE", uri: "/volumes/\(name)"))
        }
        await server.stop()
    }
    do {
        let result = try await ProcessRunner(binary: dotnet, environment: environment).run(
            ["run", "--project", project, "-p:RestoreLockedMode=true"], timeout: .seconds(1200))
        let output = String(decoding: result.stdout + result.stderr, as: UTF8.self)
        try #require(result.code == 0, "\(output.suffix(20000))")
        for scenario in [
            "generic lifecycle", "network aliases", "one-shot exit", "PostgreSQL module", "Redis module",
            "Ryuk-owned resources",
        ] {
            #expect(output.components(separatedBy: "\n").contains("PASS: " + scenario), "\(output.suffix(20000))")
        }
        #expect(output.components(separatedBy: "\n").contains("PASS: 6 .NET scenarios"), "\(output.suffix(20000))")
        // Ryuk reaps after its default reconnection timeout, then removes itself.
        let deadline = ContinuousClock.now + .seconds(60)
        while !store.snapshot().containers.isEmpty || !store.snapshot().networks.isEmpty
            || !store.snapshot().volumes.isEmpty, ContinuousClock.now < deadline
        {
            try await Task.sleep(for: .seconds(1))
        }
        #expect(store.snapshot().containers.isEmpty, "Ryuk left containers behind")
        #expect(store.snapshot().networks.isEmpty, "Ryuk left networks behind")
        #expect(store.snapshot().volumes.isEmpty, "Ryuk left volumes behind")
        let after = Set(try await runtime.containers().map { $0["configuration"]["id"].string })
        #expect(after == baseline, "native container identities differ from the pre-test baseline")
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}

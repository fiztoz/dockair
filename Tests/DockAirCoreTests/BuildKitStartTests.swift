import Foundation
import Synchronization
import Testing

@testable import DockAirCore

@Test func buildKitStarterStartsAStoppedBuilderAsItIs() async throws {
    let runtime = FixtureRuntime()
    await runtime.replaceSnapshot("buildkit", with: ["status": ["state": "stopped"]])
    let created = Mutex(0)
    try await BuildKitStarter().ensure(runtime) { created.withLock { $0 += 1 } }
    #expect(await runtime.startCount == 1)
    #expect(created.withLock { $0 } == 0)
    #expect(try await runtime.container("buildkit")["status"]["state"].string == "running")

    // A running, reachable builder is left alone.
    try await BuildKitStarter().ensure(runtime) { created.withLock { $0 += 1 } }
    #expect(await runtime.startCount == 1)
}

@Test func buildKitStarterCreatesAMissingBuilderOnceForConcurrentCallers() async throws {
    let runtime = FixtureRuntime()
    let starter = BuildKitStarter()
    let created = Mutex(0)
    let create: @Sendable () async throws -> Void = {
        created.withLock { $0 += 1 }
        try await Task.sleep(for: .milliseconds(200))
        await runtime.replaceSnapshot("buildkit", with: ["status": ["state": "running"]])
    }
    try await withThrowingTaskGroup(of: Void.self) { group in
        for _ in 0..<4 { group.addTask { try await starter.ensure(runtime, create: create) } }
        try await group.waitForAll()
    }
    #expect(created.withLock { $0 } == 1)
    #expect(await runtime.startCount == 0)
}

@Test func buildKitStarterRefusesBuildersItCannotStartSafely() async throws {
    let runtime = FixtureRuntime()
    let created = Mutex(0)
    let create: @Sendable () async throws -> Void = { created.withLock { $0 += 1 } }
    for (snapshot, text) in [
        (["status": ["state": "stopped"], "configuration": ["ssh": true]] as JSON, "forwards an SSH agent"),
        (["status": ["state": "stopping"]] as JSON, "builder is stopping"),
    ] {
        await runtime.replaceSnapshot("buildkit", with: snapshot)
        do {
            try await BuildKitStarter().ensure(runtime, create: create)
            Issue.record("expected \(text)")
        } catch let error as APIError {
            #expect(error.status == 503 && error.message.contains(text), "\(error)")
        }
    }
    // A builder that never answers fails after the readiness window.
    await runtime.replaceSnapshot("buildkit", with: ["status": ["state": "running"]])
    await runtime.probe(code: 1)
    await #expect(throws: APIError.self) {
        try await BuildKitStarter().ensure(runtime, readiness: .milliseconds(600), create: create)
    }
    #expect(await runtime.startCount == 0)
    #expect(created.withLock { $0 } == 0)
}

@Test func dockerBuildKitUpgradeStartsAStoppedBuilder() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.replaceSnapshot("buildkit", with: ["status": ["state": "stopped"]])
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    let response = await gateway.handle(try Request(method: "POST", uri: "/grpc", headers: ["upgrade": "h2c"]))
    #expect(response.status == 101)
    #expect(await runtime.startCount == 1)
}

@Test func dockerBuildKitDefersDefaultBridgeStartupWhilePeerNetworkIsActive() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.replaceSnapshot("peer", with: ["status": ["state": "running", "networks": [["network": "app"]]]])
    let gateway = Gateway(
        store: try Store(directory: directory), runtime: runtime, containerBinary: "/usr/bin/false",
        anchorDefaultNetwork: true)
    let request = try Request(method: "POST", uri: "/grpc", headers: ["upgrade": "h2c"])
    // Creating a new Apple builder would always use the built-in network.
    #expect(await gateway.handle(request).status == 409)

    var builder: JSON = ["status": ["state": "stopped"], "configuration": ["networks": [["network": "default"]]]]
    await runtime.replaceSnapshot("buildkit", with: builder)
    #expect(await gateway.handle(request).status == 409)
    #expect(await runtime.startCount == 0)

    // Reusing a builder configured on the active custom network needs no default attachment.
    builder["configuration"]["networks"] = [["network": "app"]]
    await runtime.replaceSnapshot("buildkit", with: builder)
    #expect(await gateway.handle(request).status == 101)
    #expect(await runtime.startCount == 1)
    #expect(await gateway.handle(request).status == 101)
    #expect(await runtime.startCount == 1)
}

/// Buildx picks its default driver by probing `/grpc`; a stopped builder used
/// to make it fall back to a privileged docker-container builder.
@Test(
    .enabled(if: (try? executablePath("docker")) != nil && (try? executablePath("docker-buildx")) != nil))
func buildxSelectsTheDockerDriverWhileTheBuilderIsStopped() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.replaceSnapshot("buildkit", with: ["status": ["state": "stopped"]])
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    try privateDirectory(environment["DOCKER_CONFIG"]! + "/cli-plugins")
    try FileManager.default.createSymbolicLink(
        atPath: environment["DOCKER_CONFIG"]! + "/cli-plugins/docker-buildx",
        withDestinationPath: try executablePath("docker-buildx"))
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    do {
        // The fixture does not speak BuildKit, so the worker listing is cut short.
        let result = try await docker.run(["buildx", "inspect", "--timeout", "2s"])
        let output = String(decoding: result.stdout, as: UTF8.self)
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(output.range(of: #"Driver:\s+docker\n"#, options: .regularExpression) != nil, "\(output)")
        #expect(await runtime.startCount == 1)
        #expect(await runtime.createCount == 0)
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

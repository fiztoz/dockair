import CryptoKit
import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_TESTCONTAINERS"] == "1"))
func nativeTestcontainersModules() async throws {
    try await nativeClientWorkflow(
        kind: "testcontainers", script: "verify-modules.mjs", marker: "testcontainers-modules-ok")
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_DEVCONTAINERS"] == "1"))
func nativeDevContainersCLI() async throws {
    try await nativeClientWorkflow(kind: "devcontainers", script: "verify.mjs", marker: "devcontainers-native-ok")
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_DEVCONTAINERS"] == "1"
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILD"] == "1"))
func nativeDevContainersBuild() async throws {
    try await nativeClientWorkflow(
        kind: "devcontainers", script: "verify-build.mjs", marker: "devcontainers-build-ok",
        configuration: "build/.devcontainer")
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_DEVCONTAINERS"] == "1"
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILD"] == "1"))
func nativeDevContainersRegistry() async throws {
    try await nativeClientWorkflow(
        kind: "devcontainers", script: "verify-registry.mjs", marker: "devcontainers-registry-ok")
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_DEVCONTAINERS"] == "1"
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILD"] == "1"))
func nativeDevContainersUIDImageStore() async throws {
    try await nativeClientWorkflow(
        kind: "devcontainers", script: "verify-uid.mjs", marker: "devcontainers-uid-control-ok",
        configuration: "build/.devcontainer")
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILD"] == "1"))
func nativeComposeDevelopment() async throws {
    try await nativeClientWorkflow(
        kind: "compose-development", script: "verify.mjs", marker: "compose-development-ok")
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_DEVELOPMENT"] == "1"
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILD"] == "1"))
func nativeDockAirComposeDevelopment() async throws {
    let runtime = try await NativeRuntime()
    let baseline = try await capturePhase2Profile(runtime)
    let builder = try #require(baseline.containers["buildkit"])
    try #require(["stopped", "running"].contains(builder))
    func restore() async throws {
        if builder == "stopped", try await runtime.container("buildkit")["status"]["state"].string == "running" {
            try await runtime.stop("buildkit", seconds: 10, signal: nil)
        }
        try #require(try await capturePhase2Profile(runtime) == baseline, "native inventory changed")
    }
    do {
        try await nativeClientWorkflow(
            kind: "compose-development", script: "verify.mjs", marker: "dockair-compose-development-ok",
            managedCompose: true)
    } catch {
        do { try await restore() } catch { Issue.record("Compose development cleanup failed: \(error)") }
        throw error
    }
    try await restore()
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_DEVCONTAINERS"] == "1"
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILD"] == "1"))
func nativeDevContainersCompose() async throws {
    try await nativeClientWorkflow(
        kind: "devcontainers", script: "verify-compose.mjs", marker: "devcontainers-compose-ok",
        configuration: "../compose-development/.devcontainer")
}

private func nativeClientWorkflow(
    kind: String, script: String, marker: String, configuration: String = ".devcontainer", managedCompose: Bool = false
) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    let example = root + "/examples/" + kind
    let dependency = kind == "devcontainers" ? "@devcontainers/cli" : "@testcontainers/postgresql"
    guard
        kind == "compose-development"
            || FileManager.default.fileExists(atPath: example + "/node_modules/" + dependency + "/package.json")
    else {
        throw invalid("install the pinned test clients first: npm ci --prefix examples/\(kind) --ignore-scripts")
    }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("TESTCONTAINERS_") && !$0.key.hasPrefix("RYUK_")
            && !$0.key.hasPrefix("BUILDX_") && $0.key != "DEBUG"
    }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    if managedCompose {
        environment["DOCKAIR_TEST_BINARY"] =
            ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? root + "/bin/dockair"
    }
    // The Dev Containers CLI stages Features under TMPDIR in a folder named by
    // the millisecond clock, so concurrent workflows must not share TMPDIR.
    if script == "verify-compose.mjs" {
        environment = environment.filter { !$0.key.hasPrefix("COMPOSE_") && !$0.key.hasPrefix("BUILDKIT_") }
    } else {
        environment["TMPDIR"] = directory + "/tmp"
        try privateDirectory(directory + "/tmp")
    }
    if kind == "compose-development"
        || kind == "devcontainers"
            && ["verify-build.mjs", "verify-registry.mjs", "verify-uid.mjs", "verify-compose.mjs"].contains(script)
    {
        environment["DOCKER_BUILDKIT"] = "1"
    }
    environment["TESTCONTAINERS_HOST_OVERRIDE"] = "127.0.0.1"
    environment["TESTCONTAINERS_RYUK_RECONNECTION_TIMEOUT"] = "2s"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    if let buildx = try? executablePath("docker-buildx") {
        let plugins = environment["DOCKER_CONFIG"]! + "/cli-plugins"
        try privateDirectory(plugins)
        try FileManager.default.createSymbolicLink(atPath: plugins + "/docker-buildx", withDestinationPath: buildx)
    }
    if kind == "compose-development" || script == "verify-compose.mjs",
        let compose = try? executablePath("docker-compose")
    {
        let plugins = environment["DOCKER_CONFIG"]! + "/cli-plugins"
        try privateDirectory(plugins)
        try FileManager.default.createSymbolicLink(atPath: plugins + "/docker-compose", withDestinationPath: compose)
    }
    let workspace = directory + "/dockair-workspace"
    let argument = kind == "devcontainers" ? workspace : "dockair-modules-" + newID().prefix(10)
    let composeProject: String? =
        kind == "compose-development"
        ? argument
        : script == "verify-compose.mjs"
            ? "dockair-devcontainer-"
                + SHA256.hash(data: Data(workspace.utf8)).map { String(format: "%02x", $0) }.joined().prefix(10)
            : nil
    let buildRepository =
        "vsc-dockair-workspace-"
        + SHA256.hash(data: Data(workspace.utf8)).map { String(format: "%02x", $0) }.joined()
    let buildsImage =
        kind == "devcontainers"
        && ["verify-build.mjs", "verify-registry.mjs", "verify-uid.mjs", "verify-compose.mjs"].contains(script)
    func cleanup() async {
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
        for network in store.snapshot().networks.values {
            try? await gateway.removeServiceDNS(network)
            try? await runtime.deleteNetwork(network["Name"].string)
        }
        if buildsImage || composeProject != nil, let images = try? await runtime.images() {
            for image in images {
                let reference = image["configuration"]["name"].string
                let repository = imageRepository(reference).split(separator: "/").last.map(String.init) ?? ""
                if repository == buildRepository || repository.hasPrefix(buildRepository + "-")
                    || composeProject.map({ repository == $0 + "-app" || repository.hasPrefix($0 + "-app-") }) == true
                {
                    if script == "verify-compose.mjs" || managedCompose {
                        try? await runtime.untagImage(image["buildReference"].string)
                    } else {
                        try? await runtime.deleteImage(reference)
                    }
                }
            }
        }
    }
    do {
        if kind == "devcontainers" {
            try privateDirectory(argument)
            try FileManager.default.copyItem(atPath: example + "/" + configuration, toPath: argument + "/.devcontainer")
        }
        let result = try await ProcessRunner(binary: try executablePath("node"), environment: environment).run(
            [example + "/" + script, argument] + (managedCompose ? ["--dockair"] : []), timeout: .seconds(300))
        let output = String(decoding: result.stdout + result.stderr, as: UTF8.self)
        try #require(result.code == 0, "\(output)")
        try #require(output.contains(marker))
        if kind == "compose-development"
            || ["verify-registry.mjs", "verify-uid.mjs", "verify-compose.mjs"].contains(script)
        {
            print(output)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while ContinuousClock.now < deadline && !store.snapshot().containers.isEmpty {
            try await Task.sleep(for: .milliseconds(100))
        }
        let snapshot = store.snapshot()
        #expect(snapshot.containers.isEmpty)
        #expect(snapshot.volumes.isEmpty)
        #expect(snapshot.networks.isEmpty)
        await cleanup()
    } catch {
        if script == "verify-compose.mjs" {
            for record in store.snapshot().containers.values {
                let native = try? await runtime.container(record.runtimeName)
                print(
                    "Compose teardown record \(record.name): \(record.id), native state \(native?["status"]["state"].string ?? "absent")"
                )
            }
        }
        await cleanup()
        throw error
    }
}

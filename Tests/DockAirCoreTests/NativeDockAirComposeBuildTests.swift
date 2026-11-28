import Foundation
import Testing

@testable import DockAirCore

/// Apple's platform inventory can include BuildKit attestations alongside runnable variants.
func isComposeBuildAttestation(_ variant: JSON) -> Bool {
    let platform = variant["platform"]
    let layers = variant["layers"].array
    return platform["os"] == "unknown" && platform["architecture"] == "unknown" && !layers.isEmpty
        && layers.allSatisfy { $0["mediaType"] == "application/vnd.in-toto+json" }
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_MATRIX"] == "1"))
func nativeDockAirComposeTwoPlatformBuild() async throws {
    let runtime = try await NativeRuntime()
    let baseline = try await capturePhase2Profile(runtime)
    let builder = try #require(baseline.containers["buildkit"])
    try #require(["stopped", "running"].contains(builder))
    let project = "matrix-" + String(newID().prefix(12))
    let image = "dockair.invalid/" + project + ":dev"
    try #require(!baseline.images.contains { $0.hasPrefix(image + "|") })
    let directory = try temporaryDirectory()
    let context = directory + "/context"
    try privateDirectory(context)
    let source = """
        package main
        import ("fmt"; "runtime")
        func main() { fmt.Println("\(project)", runtime.GOOS + "/" + runtime.GOARCH) }
        """
    try await compileLinuxProbes(source, directory: directory, context: context)
    let dockerfile = "FROM scratch\nARG TARGETARCH\nCOPY probe-$TARGETARCH /probe\nENTRYPOINT [\"/probe\"]\n"
    try Data(dockerfile.utf8).write(to: URL(fileURLWithPath: context + "/Dockerfile"))
    let yaml = """
        services:
          arm:
            image: \(image)
            platform: linux/arm64
            build:
              context: ./context
              platforms: [linux/amd64, linux/arm64]
              network: none
            network_mode: none
            pull_policy: never
          intel:
            image: \(image)
            platform: linux/amd64
            network_mode: none
            pull_policy: never
        """
    let file = directory + "/compose.yaml"
    try Data(yaml.utf8).write(to: URL(fileURLWithPath: file))
    let client = directory + "/docker"
    try privateDirectory(client + "/cli-plugins")
    for plugin in ["docker-buildx", "docker-compose"] {
        try FileManager.default.createSymbolicLink(
            atPath: client + "/cli-plugins/" + plugin, withDestinationPath: try executablePath(plugin))
    }
    var environment = ProcessInfo.processInfo.environment.filter { key, _ in
        !["DOCKER_", "COMPOSE_", "DOCKAIR_", "BUILDKIT_", "BUILDX_"].contains(where: key.hasPrefix)
    }
    environment["DOCKER_CONFIG"] = client
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let dockair = ProcessRunner(
        binary: root.appendingPathComponent(".build/debug/dockair").path, environment: environment)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    let args = ["compose", "--socket", server.socket, "-f", file, "-p", project]
    func cleanup() async throws {
        for record in store.snapshot().containers.values
        where record.config["Labels"]["com.dockair.compose.project"].string == project {
            _ = try await gateway.deleteContainer(
                Request(method: "DELETE", uri: "/containers/\(record.id)?force=true"), ref: record.id)
        }
        if try await runtime.imageReferenceNames().contains(image) { try await runtime.untagImage(image) }
        if builder == "stopped", try await runtime.container("buildkit")["status"]["state"].string == "running" {
            try await runtime.stop("buildkit", seconds: 10, signal: nil)
        }
    }
    do {
        _ = try await dockair.checked(args + ["build"], timeout: .seconds(180))
        let index = try await runtime.image(image)
        let platforms = index["variants"].array.filter { !isComposeBuildAttestation($0) }.map {
            $0["platform"]["os"].string + "/" + $0["platform"]["architecture"].string
        }
        try #require(platforms.sorted() == ["linux/amd64", "linux/arm64"])
        try #require(store.snapshot().containers.isEmpty)
        // Making a rebuild impossible proves both services use the one locally installed tag.
        try FileManager.default.removeItem(atPath: context + "/Dockerfile")
        _ = try await dockair.checked(args + ["up", "-d", "--no-build"], timeout: .seconds(120))
        let id = index["configuration"]["descriptor"]["digest"].string
        try #require(id.hasPrefix("sha256:"))
        for (service, platform) in [("arm", "linux/arm64"), ("intel", "linux/amd64")] {
            let name = project + "-" + service + "-1"
            let host = ["--host", "unix://" + server.socket]
            let status = try await docker.checked(host + ["wait", name])
            try #require(String(decoding: status, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "0")
            let logs = try await docker.checked(host + ["logs", name])
            try #require(
                String(decoding: logs, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == project + " "
                    + platform)
            let record = try store.container(name)
            let native = try await runtime.container(record.runtimeName)
            try #require(
                record.platform == platform && native["configuration"]["image"]["descriptor"]["digest"].string == id)
            print("Compose service \(service) executed \(platform) from \(id)")
        }
        _ = try await dockair.checked(args + ["down"])
        try await cleanup()
    } catch {
        do { try await cleanup() } catch { Issue.record("Compose matrix cleanup failed: \(error)") }
        await server.stop()
        if try await capturePhase2Profile(runtime) == baseline { try FileManager.default.removeItem(atPath: directory) }
        throw error
    }
    await server.stop()
    try #require(try await capturePhase2Profile(runtime) == baseline, "retained fixture \(directory)")
    try FileManager.default.removeItem(atPath: directory)
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_ENGINE"] == "1"
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILD"] == "1"))
func nativeDockAirComposeBuildFromCheckout() async throws {
    let runtime = try await NativeRuntime()
    _ = try await runtime.image("python:3.12-alpine")
    let baseline = try await capturePhase2Profile(runtime)
    let builder = try #require(baseline.containers["buildkit"], "Configure the managed Apple builder first")
    try #require(["running", "stopped"].contains(builder))
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let directory = try temporaryDirectory()
    let checkout = URL(fileURLWithPath: directory + "/checkout")
    try FileManager.default.copyItem(at: root.appendingPathComponent("examples/compose-build"), to: checkout)
    let project = "dockairbuild-" + String(newID().prefix(12))
    let image = try runtime.normalizeImageReference(project + "-web:latest")
    try #require(!baseline.images.contains { $0.hasPrefix(image + "|") })
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    let name = project + "-web-1"
    var environment = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("BUILDX_") && !$0.key.hasPrefix("COMPOSE_")
            && !$0.key.hasPrefix("BUILDKIT_") && !$0.key.hasPrefix("DOCKAIR_")
    }
    environment["DOCKER_CONFIG"] = directory + "/client"
    let plugins = directory + "/client/cli-plugins"
    let dockair = ProcessRunner(
        binary: root.appendingPathComponent(".build/debug/dockair").path, environment: environment)
    let compose = [
        "compose", "--socket", server.socket, "-p", project, "-f", checkout.appendingPathComponent("compose.yaml").path,
    ]
    let up = compose + ["up", "-d", "--wait"]
    func checkService(_ body: String) async throws -> (id: String, port: String, digest: String) {
        let response = await gateway.handle(try Request(method: "GET", uri: "/containers/\(name)/json"))
        try #require(response.status == 200)
        let data = try JSON.decode(response.body)
        try #require(data["State"]["Health"]["Status"].string == "healthy")
        let binding = try #require(data["NetworkSettings"]["Ports"]["8080/tcp"].array.first)
        try #require(binding["HostIp"].string == "127.0.0.1")
        let port = binding["HostPort"].string
        let page = try await ProcessRunner(binary: "/usr/bin/curl").checked([
            "--noproxy", "*", "--fail", "--silent", "--show-error", "--max-time", "10", "http://127.0.0.1:\(port)/",
        ])
        try #require(String(decoding: page, as: UTF8.self).trimmingCharacters(in: .newlines) == body)
        let record = try store.container(data["Id"].string)
        let native = try await runtime.container(record.runtimeName)
        try #require(native["configuration"]["runtimeHandler"].string == "container-runtime-linux")
        let digest = try await runtime.image(image)["configuration"]["descriptor"]["digest"].string
        try #require(!data["Id"].string.isEmpty && digest.hasPrefix("sha256:"))
        return (data["Id"].string, port, digest)
    }
    func cleanup() async throws {
        for record in store.snapshot().containers.values
        where record.config["Labels"]["com.dockair.compose.project"].string == project {
            let response = await gateway.handle(
                try Request(method: "DELETE", uri: "/containers/\(record.id)?force=true"))
            try #require(response.status == 204 || response.status == 404)
        }
        if try await runtime.images().contains(where: { $0["buildReference"].string == image }) {
            try await runtime.untagImage(image)
        }
        if builder == "stopped", try await runtime.container("buildkit")["status"]["state"].string == "running" {
            try await runtime.stop("buildkit", seconds: 10, signal: nil)
        }
    }
    do {
        try privateDirectory(plugins)
        for plugin in ["docker-compose", "docker-buildx"] {
            try FileManager.default.createSymbolicLink(
                atPath: plugins + "/" + plugin, withDestinationPath: try executablePath(plugin))
        }
        _ = try await dockair.checked(up, timeout: .seconds(240))
        let first = try await checkService("First checkout")
        let source = checkout.appendingPathComponent("web/index.html")
        try FileManager.default.removeItem(at: source)
        // A normal repeat must use its local image even when the context would fail a new build.
        _ = try await dockair.checked(up, timeout: .seconds(90))
        let reused = try await checkService("First checkout")
        try #require(reused == first)
        let failure = try await dockair.run(up + ["--build"], timeout: .seconds(180))
        let diagnostic = String(decoding: failure.stdout + failure.stderr, as: UTF8.self)
        try #require(failure.code != 0 && diagnostic.contains("index.html"), "\(diagnostic)")
        let preserved = try await checkService("First checkout")
        try #require(preserved == first)
        try Data("Edited checkout\n".utf8).write(to: source)
        _ = try await dockair.checked(up + ["--build"], timeout: .seconds(240))
        let rebuilt = try await checkService("Edited checkout")
        try #require(rebuilt.id != first.id && rebuilt.digest != first.digest)
        _ = try await dockair.checked(up, timeout: .seconds(90))
        let reusedRebuild = try await checkService("Edited checkout")
        try #require(reusedRebuild == rebuilt)
        _ = try await dockair.checked(compose + ["down"], timeout: .seconds(90))
        try Data("Standalone build\n".utf8).write(to: source)
        _ = try await dockair.checked(compose + ["build"], timeout: .seconds(240))
        try #require(store.snapshot().containers.isEmpty && store.snapshot().networks.isEmpty)
        try FileManager.default.removeItem(at: source)
        _ = try await dockair.checked(up + ["--no-build"], timeout: .seconds(90))
        let standalone = try await checkService("Standalone build")
        try #require(standalone.digest != rebuilt.digest)
        for _ in 0..<2 { _ = try await dockair.checked(compose + ["down"], timeout: .seconds(90)) }
        try #require(store.snapshot().containers.isEmpty && store.snapshot().networks.isEmpty)
        print(
            "Compose build served healthy HTTP before and after editing the checkout; failed rebuild preserved the prior service."
        )
        print("First container \(first.id), image \(first.digest), port \(first.port)")
        print("Rebuilt container \(rebuilt.id), image \(rebuilt.digest), port \(rebuilt.port)")
        print("Standalone build container \(standalone.id), image \(standalone.digest), port \(standalone.port)")
    } catch {
        do { try await cleanup() } catch { Issue.record("Compose build cleanup failed: \(error)") }
        await server.stop()
        if try await capturePhase2Profile(runtime) == baseline {
            try FileManager.default.removeItem(atPath: directory)
        } else {
            Issue.record("Native inventory changed; retained fixture \(directory)")
        }
        throw error
    }
    await server.stop()
    try await cleanup()
    try #require(try await capturePhase2Profile(runtime) == baseline, "retained fixture \(directory)")
    try FileManager.default.removeItem(atPath: directory)
    print(
        "Compose build restored \(baseline.images.count) image references, \(baseline.containers.count) containers, \(baseline.networks.count) networks and \(baseline.volumes.count) volumes."
    )
}

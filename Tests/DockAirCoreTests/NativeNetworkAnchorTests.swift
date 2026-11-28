import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_DEFAULT_ANCHOR"] == "1"))
func nativeAnchoredDefaultNetworkPreservesDNSAndPublishedPort() async throws {
    let runtime = try await NativeRuntime()
    let image = "python:3.12-alpine"
    _ = try await runtime.image(image)
    _ = try await runtime.image(serviceDNSImage)
    let baseline = try await capturePhase2Profile(runtime)
    if let anchorState = baseline.containers[defaultAnchorName] {
        try #require(anchorState == "running", "leave the existing stopped anchor in its original state")
        let existing = try await runtime.container(defaultAnchorName)
        try #require(ownsDefaultAnchor(existing), "another resource occupies the anchor name")
    }
    let directory = try temporaryDirectory()
    var keepDirectory = false
    defer {
        if keepDirectory {
            print("anchor fixture retained at " + directory)
        } else {
            try? FileManager.default.removeItem(atPath: directory)
        }
    }
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime, anchorDefaultNetwork: true)
    let socket = directory + "/docker.sock"
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(directory + "/docker-config")
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let curl = ProcessRunner(binary: try executablePath("curl"))
    let prefix = "dockair-anchor-" + String(newID().prefix(10))
    let network = prefix + "-net"
    let peer = prefix + "-peer"
    let app = prefix + "-app"
    var server: GatewayServer?

    @discardableResult
    func command(_ args: [String]) async throws -> String {
        let result = try await docker.run(args, timeout: .seconds(90))
        try #require(result.code == 0, "\(args): \(String(decoding: result.stderr, as: UTF8.self))")
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func cleanup() async throws {
        await server?.stop()
        for record in store.snapshot().containers.values {
            _ = try await gateway.deleteContainer(
                Request(method: "DELETE", uri: "/containers/\(record.id)?force=true"), ref: record.id)
        }
        for record in store.snapshot().networks.values { try await gateway.removeNetwork(record) }
        // A concurrent gateway can own the same globally named helper. Its private
        // Corefile mount distinguishes it from one created by this fixture.
        if baseline.containers[defaultAnchorName] == nil,
            let anchor = try await runtime.containers().first(where: { $0["id"].string == defaultAnchorName }),
            await gateway.ownsLocalDefaultAnchor(anchor)
        {
            try await runtime.delete(defaultAnchorName, force: true)
        }
        let final = try await capturePhase2Profile(runtime)
        try #require(final == baseline, "anchor test must restore its initial native inventory")
    }

    do {
        server = try await GatewayServer.start(gateway: gateway, socket: socket)
        let anchor = try await runtime.container(defaultAnchorName)
        try #require(ownsDefaultAnchor(anchor) && containerState(anchor) == "running")
        try #require(anchor["status"]["networks"].array.contains { $0["network"].string == "default" })

        try await command(["network", "create", network])
        try await command([
            "run", "-d", "--pull=never", "--name", peer, "--network", network, "--network-alias", "peer-alias",
            "--memory", "256m", image, "sleep", "600",
        ])
        let nativePeer = try await runtime.container(peer)
        let attachment = try #require(nativePeer["status"]["networks"].array.first { $0["network"].string == network })
        let peerIP = try #require(attachment["ipv4Address"].string.split(separator: "/").first.map(String.init))
        func checkDNS() async throws {
            let answer = try await command([
                "exec", peer, "python3", "-c", "import socket; print(socket.gethostbyname('peer-alias'))",
            ])
            try #require(answer == peerIP)
        }

        try await checkDNS()
        try await command([
            "run", "-d", "--pull=never", "--name", app, "--memory", "256m", "-p", "127.0.0.1::8080", image,
            "sh", "-c", "cd /tmp && printf '%s' \"$1\" > index.html && exec python3 -m http.server 8080", "sh", app,
        ])
        let bindings = try store.container(app).config["HostConfig"]["PortBindings"]["8080/tcp"].array
        let binding = try #require(bindings.first)
        try #require(binding["HostIp"].string == "127.0.0.1")
        let port = try #require(UInt16(binding["HostPort"].string))
        func checkHTTP() async throws {
            let result = try await curl.run(
                [
                    "--noproxy", "*", "--silent", "--show-error", "--fail", "--connect-timeout", "2", "--max-time",
                    "3", "--retry", "5", "--retry-connrefused", "--retry-delay", "1", "http://127.0.0.1:\(port)/",
                ], timeout: .seconds(30))
            try #require(result.code == 0)
            try #require(String(decoding: result.stdout, as: UTF8.self) == app)
        }

        try await checkDNS()
        try await checkHTTP()
        try await command(["rm", "-f", peer])
        try await command(["network", "rm", network])
        try await checkHTTP()
    } catch {
        do { try await cleanup() } catch {
            keepDirectory = true
            Issue.record("anchor fixture cleanup failed: \(error)")
        }
        throw error
    }
    do { try await cleanup() } catch {
        keepDirectory = true
        throw error
    }
}

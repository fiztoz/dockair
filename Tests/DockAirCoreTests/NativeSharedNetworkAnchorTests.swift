import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_SHARED_ANCHOR"] == "1"))
func nativeTwoGatewaysShareDefaultBridgeUntilLastConsumerExits() async throws {
    let runtime = try await NativeRuntime()
    let before = try await capturePhase2Profile(runtime)
    try #require(before.containers[defaultAnchorName] == nil, "this ownership test needs a fresh default anchor")
    let image = "python:3.12-alpine"
    for reference in [image, serviceDNSImage] { _ = try await runtime.image(reference) }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    let dir = try temporaryDirectory()
    let prefix = "shared-anchor-" + newID().prefix(10)
    let network = prefix + "-net"
    let peer = prefix + "-peer"
    let web = prefix + "-web"
    let owner = dir + "/owner"
    let borrower = dir + "/borrower"
    var env = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("DOCKAIR_")
    }
    env["DOCKER_CONFIG"] = dir + "/client"
    try privateDirectory(dir + "/client")
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: env)
    let curl = ProcessRunner(binary: try executablePath("curl"))
    let fs = FileManager.default

    func gateway(_ state: String, _ action: String, enabled: Bool = true) async throws {
        var environment = env
        environment["DOCKAIR_DEFAULT_NETWORK_ANCHOR"] = enabled ? "1" : "0"
        let cli = ProcessRunner(binary: binary, environment: environment)
        _ = try await cli.checked([action, "--data-dir", state, "--socket", state + ".sock"])
    }

    @discardableResult
    func client(_ arguments: [String]) async throws -> String {
        let result = try await docker.checked(
            ["--host", "unix://" + borrower + ".sock"] + arguments, timeout: .seconds(90))
        return String(decoding: result, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func anchor() async throws -> JSON? {
        try await runtime.containers().first { $0["id"].string == defaultAnchorName }
    }

    func cleanup() async throws {
        // Only the borrower creates Docker resources. Both stores and both sockets are private.
        if fs.fileExists(atPath: borrower + ".sock") {
            for name in [web, peer] { _ = try? await client(["rm", "-f", name]) }
            _ = try? await client(["network", "rm", network])
            try await gateway(borrower, "stop")
        }
        if fs.fileExists(atPath: owner + ".sock") { try await gateway(owner, "stop") }
        let owned = [owner, borrower].map { URL(fileURLWithPath: $0 + "/anchor").resolvingSymlinksInPath().path }
        if let helper = try await anchor(), ownsDefaultAnchor(helper),
            helper["configuration"]["mounts"].array.contains(where: {
                $0["destination"].string == "/config"
                    && owned.contains(URL(fileURLWithPath: $0["source"].string).resolvingSymlinksInPath().path)
            })
        {
            try await runtime.delete(defaultAnchorName, force: true)
        }
        try #require(try await capturePhase2Profile(runtime) == before, "inspect retained fixture at \(dir)")
        try fs.removeItem(atPath: dir)
    }

    do {
        try await gateway(owner, "start")
        let original = try #require(try await anchor())
        try #require(ownsDefaultAnchor(original) && containerState(original) == "running")
        let started = try #require(original["status"]["startedDate"].optionalString)
        try await gateway(borrower, "start")
        try await client(["network", "create", network])
        try await client([
            "run", "-d", "--pull=never", "--name", peer, "--network", network, "--network-alias", "reader",
            "--memory", "256m", image, "sleep", "300",
        ])
        let attachment = try #require(
            try await runtime.container(peer)["status"]["networks"].array.first { $0["network"].string == network })
        let address = try #require(attachment["ipv4Address"].string.split(separator: "/").first.map(String.init))
        func verifyDNS() async throws {
            let result = try await client([
                "exec", peer, "python3", "-c", "import socket; print(socket.gethostbyname('reader'))",
            ])
            try #require(result == address)
        }
        try await verifyDNS()
        try await gateway(owner, "stop")
        try await gateway(owner, "start", enabled: false)
        try #require(
            try await anchor()?["status"]["startedDate"].string == started,
            "owner opt-out interrupted the borrower's bridge")

        try await client([
            "run", "-d", "--pull=never", "--name", web, "-p", "127.0.0.1::8080", "--memory", "256m",
            image, "sh", "-ec", "cd /tmp && printf '%s' \"$1\" > index.html && exec python3 -m http.server 8080", "sh",
            web,
        ])
        let endpoint = try await client(["port", web, "8080/tcp"])
        try #require(endpoint.hasPrefix("127.0.0.1:") && UInt16(endpoint.dropFirst("127.0.0.1:".count)) != nil)
        let body = try await curl.checked([
            "--noproxy", "*", "--silent", "--show-error", "--fail", "--max-time", "3", "--retry", "5",
            "--retry-connrefused",
            "--retry-delay", "1", "http://" + endpoint + "/",
        ])
        try #require(String(decoding: body, as: UTF8.self) == web)
        try await verifyDNS()
        try await client(["rm", "-f", web, peer])
        try await client(["network", "rm", network])

        // With no workloads left, only the second process's shared lease keeps the original helper alive.
        try await Task.sleep(for: .seconds(3))
        try #require(try await anchor()?["status"]["startedDate"].string == started)
        try await gateway(borrower, "stop")
        let until = ContinuousClock.now + .seconds(15)
        while try await anchor() != nil && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(100)) }
        try #require(
            try await anchor() == nil, "the opted-out owner must retire its helper when the last consumer exits")
        print("shared-anchor-ok: same helper across owner opt-out, peer DNS and published HTTP, final retirement")
    } catch {
        do { try await cleanup() } catch { Issue.record("shared anchor cleanup failed at \(dir): \(error)") }
        throw error
    }
    try await cleanup()
}

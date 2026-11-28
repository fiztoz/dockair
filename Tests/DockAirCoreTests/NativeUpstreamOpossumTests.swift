import Darwin
import Foundation
import Testing

@testable import DockAirCore

/// scutil reports each macOS resolver separately. Other suffixes, scoped-only resolvers and
/// Apple's localhost-redirection port (1053) cannot provide the container host table.
private func hasOpossumResolver(_ configuration: String, domain: String) -> Bool {
    let unscoped = configuration.components(separatedBy: "DNS configuration (for ").first ?? ""
    return unscoped.components(separatedBy: "resolver #").dropFirst().contains { resolver in
        var suffix = ""
        var port = ""
        var nameservers: [String] = []
        for line in resolver.components(separatedBy: .newlines) {
            let fields = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count == 2 else { continue }
            switch fields[0] {
            case "domain": suffix = fields[1].lowercased()
            case "port": port = fields[1]
            default:
                if fields[0].hasPrefix("nameserver[") { nameservers.append(fields[1]) }
            }
        }
        return suffix == domain && port == "2053" && nameservers == ["127.0.0.1"]
    }
}

@Test func upstreamOpossumRequiresTheAppleHostTableForTheChosenDomain() {
    let valid = "resolver #2\n  domain : opossum\n  nameserver[0] : 127.0.0.1\n  port : 2053\n"
    #expect(hasOpossumResolver(valid, domain: "opossum"))
    #expect(!hasOpossumResolver(valid, domain: "another.test"))
    #expect(!hasOpossumResolver(valid.replacingOccurrences(of: "2053", with: "1053"), domain: "opossum"))
    #expect(!hasOpossumResolver(valid + "  nameserver[1] : 192.0.2.1\n", domain: "opossum"))
    #expect(!hasOpossumResolver("DNS configuration (for scoped queries)\n" + valid, domain: "opossum"))
    #expect(
        !hasOpossumResolver(valid.replacingOccurrences(of: "  port", with: "resolver #3\n  port"), domain: "opossum"))
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_UPSTREAM_OPOSSUM"] == "1"))
func nativeUpstreamOpossumIngress() async throws {
    try #require(geteuid() != 0, "Run this test as an ordinary macOS user.")
    let host = ProcessInfo.processInfo.environment
    let suffix = (host["DOCKAIR_TEST_OPOSSUM_DOMAIN"] ?? "opossum").lowercased()
    let resolver = try await ProcessRunner(binary: "/usr/sbin/scutil").checked(["--dns"])
    let domainConfigured = hasOpossumResolver(String(decoding: resolver, as: UTF8.self), domain: suffix)
    try #require(
        domainConfigured,
        "The ordinary macOS resolver must already route \(suffix) to Apple's container DNS at 127.0.0.1:2053.")
    let upstream = try executablePath(host["DOCKAIR_TEST_OPOSSUM_BIN"] ?? "opossum")
    let container = try executablePath("container")
    _ = try await ProcessRunner(binary: container).checked(["system", "status"])
    let runtime = try await NativeRuntime()
    let inventory = try await runtime.containers()
    let anchor = try #require(
        inventory.first { $0["id"].string == defaultAnchorName },
        "Start DockAir with its default bridge anchor before the test.")
    try #require(
        ownsDefaultAnchor(anchor) && anchor["status"]["state"].string == "running"
            && anchor["status"]["networks"].array.contains { $0["network"].string == "default" },
        "Start DockAir with its default bridge anchor before the test.")
    for image in ["nginx:1.27-alpine", "python:3.12-alpine", "postgres:17.6-alpine", "redis:7.4.5-alpine"] {
        _ = try await runtime.image(image)
    }
    let project = "opa-proof-" + String(newID().prefix(12))
    let services = ["gateway", "api", "postgres", "cache"]
    let network = project + "-net"
    let expectedVolumes = [project + "_postgres-data", project + "_redis-data"]
    let baseline = try await capturePhase2Profile(runtime)
    // Opossum seeds new volumes with temporary named containers before starting the database.
    let expectedNames = services.map { "\($0).\(project).\(suffix)" } + expectedVolumes.map { "seed-\($0).\(suffix)" }
    try #require(Set(expectedNames).isDisjoint(with: baseline.containers.keys))
    try #require(!baseline.networks.contains(network) && Set(baseline.volumes).isDisjoint(with: expectedVolumes))

    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let temp = URL(fileURLWithPath: try temporaryDirectory())
    var retain = false
    defer { if !retain { try? FileManager.default.removeItem(at: temp) } }
    for path in [
        "examples/compose-opossum/docker-compose.yml", "examples/compose-opossum/app.py",
        "examples/compose-opossum/nginx.conf", "examples/compose-stack/bootstrap/stackdb.py",
    ] {
        let dest = temp.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: repo.appendingPathComponent(path), to: dest)
    }
    let port = try availablePort()
    let overlay = temp.appendingPathComponent("port.yaml")
    try Data("services:\n  gateway:\n    ports: !override [\"127.0.0.1:\(port):80\"]\n".utf8).write(to: overlay)
    let envFile = temp.appendingPathComponent("empty.env")
    try Data().write(to: envFile)
    var environment = host.filter { ["HOME", "PATH", "USER", "LOGNAME", "LANG", "LC_ALL", "TMPDIR"].contains($0.key) }
    let dockerConfig = temp.appendingPathComponent("docker")
    try privateDirectory(dockerConfig.path)
    environment["DOCKER_CONFIG"] = dockerConfig.path
    environment["OPOSSUM_CONTAINER_BIN"] = container
    environment["XDG_STATE_HOME"] = temp.appendingPathComponent("opossum-state").path
    let client = ProcessRunner(binary: upstream, environment: environment)
    let options = [
        "--dns-domain", suffix, "-p", project, "--env-file", envFile.path, "-f",
        temp.appendingPathComponent("examples/compose-opossum/docker-compose.yml").path, "-f", overlay.path,
    ]
    let plan = try await client.checked(options + ["config", "--services"])
    try #require(
        Set(String(decoding: plan, as: UTF8.self).split(whereSeparator: \.isWhitespace).map(String.init))
            == Set(services))
    func cleanup() async throws {
        let down = try await client.run(options + ["down", "--volumes"], timeout: .seconds(120))
        try #require(try await capturePhase2Profile(runtime) == baseline, "Inventory changed; fixture at \(temp.path)")
        try #require(down.code == 0, "\(String(decoding: down.stderr, as: UTF8.self))")
    }

    do {
        // The outer deadline also bounds upstream's dependency-health phase before its final --wait.
        _ = try await client.checked(
            options + ["up", "--no-supervisor", "--no-build", "--wait", "--wait-timeout", "90"], timeout: .seconds(180))
        for service in services {
            let guest = try await runtime.container("\(service).\(project).\(suffix)")
            try #require(guest["configuration"]["labels"]["opossum.project"].string == project)
            try #require(guest["status"]["state"].string == "running")
        }
        let gatewayName = "gateway.\(project).\(suffix)"
        let gateway = try await runtime.container(gatewayName)
        let address = try #require(gateway["status"]["networks"].array.first { $0["network"].string == network })
        let ipv4 = try #require(address["ipv4Address"].string.split(separator: "/").first.map(String.init))
        let hostLookup = try await ProcessRunner(binary: "/usr/bin/dscacheutil").checked([
            "-q", "host", "-a", "name", gatewayName,
        ])
        let answers = String(decoding: hostLookup, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap {
            line -> String? in
            let fields = line.split(whereSeparator: \.isWhitespace)
            return fields.count == 2 && fields[0] == "ip_address:" ? String(fields[1]) : nil
        }
        try #require(Set(answers) == [ipv4], "macOS must resolve \(gatewayName) to its actual project attachment")
        let published = try await client.checked(options + ["port", "gateway", "80"])
        let endpoint = String(decoding: published, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        try #require(endpoint == "127.0.0.1:\(port)")
        func request(_ method: String, _ url: String) async throws -> JSON {
            let data = try await ProcessRunner(binary: "/usr/bin/curl").checked([
                "-q", "--noproxy", "*", "--ipv4", "--fail", "--silent", "--show-error", "--max-time", "10",
                "--request", method, url,
            ])
            return try JSON.decode(data)
        }
        // The nginx listener may only just be starting when its (already healthy) API dependency is ready.
        let publishedURL = "http://" + endpoint
        let expectedHealth: JSON = [
            "status": "ok", "platform": "Apple Container / MicroVM", "postgres": 1, "redis": "PONG",
        ]
        let deadline = ContinuousClock.now + .seconds(20)
        while true {
            do {
                let health = try await request("GET", publishedURL + "/health")
                try #require(health == expectedHealth)
                break
            } catch let error as CommandError {
                if ContinuousClock.now >= deadline { throw error }
                try await Task.sleep(for: .milliseconds(250))
            }
        }
        try #require(try await request("GET", "http://" + gatewayName + "/health") == expectedHealth)
        let visitsURL = publishedURL + "/visits"
        try #require(try await request("GET", visitsURL) == ["visits": 0])
        try #require(try await request("POST", visitsURL) == ["visits": 1])
        try #require(try await request("GET", visitsURL) == ["visits": 1])
    } catch {
        do { try await cleanup() } catch {
            retain = true
            Issue.record("Upstream Opossum cleanup failed; retained \(temp.path): \(error)")
        }
        throw error
    }
    do { try await cleanup() } catch {
        retain = true
        throw error
    }
}

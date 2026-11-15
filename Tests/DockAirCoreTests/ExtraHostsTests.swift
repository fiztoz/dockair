import Foundation
import Testing

@testable import DockAirCore

@Test func hostsContentsFollowMobysLayoutAndKeepOneLength() throws {
    let entries = ["db:10.0.0.5", "v6:fd00::5", "host.docker.internal:host-gateway"]
    let created = String(
        decoding: try hostsContents(entries, gateway: nil, selfAddress: nil, hostname: ""), as: UTF8.self)
    let started = String(
        decoding: try hostsContents(
            entries, gateway: "192.168.64.1", selfAddress: "192.168.64.23", hostname: "web.test."),
        as: UTF8.self)
    #expect(created.utf8.count == started.utf8.count)
    #expect(started.utf8.count == hostsFileLength(entries) && started.utf8.count % 512 == 0)
    let records = started.split(separator: "\n").filter { !$0.hasPrefix("#") }.map(String.init)
    #expect(
        records == [
            "127.0.0.1\tlocalhost", "::1\tlocalhost ip6-localhost ip6-loopback", "fe00::0\tip6-localnet",
            "ff00::0\tip6-mcastprefix", "ff02::1\tip6-allnodes", "ff02::2\tip6-allrouters", "10.0.0.5\tdb",
            "fd00::5\tv6", "192.168.64.1\thost.docker.internal", "192.168.64.23\tweb.test web",
        ])
    // Before the gateway and the attachment exist, those records are left out.
    #expect(!created.contains("host.docker.internal") && !created.contains("web"))
    for line in started.split(separator: "\n", omittingEmptySubsequences: false).dropLast() {
        #expect(line.utf8.count < 64)
    }
    let bare = String(
        decoding: try hostsContents(["db:10.0.0.5"], gateway: nil, selfAddress: "10.0.0.9", hostname: "abc"),
        as: UTF8.self)
    #expect(bare.contains("10.0.0.9\tabc\n"))
}

@Test func extraHostsValidationFollowsMoby() throws {
    try validateExtraHosts(["db:10.0.0.5", "v6:::1", "gw:host-gateway", "a.b-c_d:192.168.1.1"], networkMode: "")
    for (entry, text) in [
        ("nocolon", "bad format for add-host"), (":10.0.0.5", "bad format for add-host"),
        ("a b:10.0.0.5", "bad format for add-host"), ("x#y:10.0.0.5", "bad format for add-host"),
        ("db:not-an-ip", "invalid IP address in add-host: \"not-an-ip\""), ("db:", "invalid IP address in add-host"),
    ] {
        do {
            try validateExtraHosts([entry], networkMode: "")
            Issue.record("expected \(text) for \(entry)")
        } catch {
            #expect(String(describing: error).contains(text), "\(entry): \(error)")
        }
    }
    #expect(throws: (any Error).self) { try validateExtraHosts(["gw:host-gateway"], networkMode: "none") }
    try validateExtraHosts(["db:10.0.0.5"], networkMode: "none")
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func extraHostsDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    func call(_ arguments: [String]) async throws -> String {
        let result = try await docker.run(arguments)
        try #require(result.code == 0, "\(arguments): \(String(decoding: result.stderr, as: UTF8.self))")
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    do {
        let id = try await call([
            "create", "--add-host", "db:10.0.0.5", "--add-host", "host.docker.internal:host-gateway", "alpine:3.22",
            "sleep", "300",
        ])
        let record = try #require(store.snapshot().containers[id])
        let path = try #require(record.hostsPath)
        #expect(path == store.directory + "/hosts/" + id)
        #expect(await runtime.lastRecord?.hostsPath == path)
        let created = try String(contentsOfFile: path, encoding: .utf8)
        #expect(created.contains("10.0.0.5\tdb\n") && !created.contains(record.runtimeName))
        var info = stat()
        #expect(lstat(path, &info) == 0 && info.st_mode & 0o777 == 0o644)
        #expect(
            try await call(["inspect", "--format", "{{json .HostConfig.ExtraHosts}}", id])
                == #"["db:10.0.0.5","host.docker.internal:host-gateway"]"#)

        // Start writes the self record and the gateway from the attachment, at the same size.
        _ = try await call(["start", id])
        let started = try String(contentsOfFile: path, encoding: .utf8)
        #expect(started.utf8.count == created.utf8.count)
        #expect(started.contains("10.0.0.1\thost.docker.internal\n"), "\(started)")
        #expect(started.contains("\t\(record.runtimeName)\n"), "\(started)")
        _ = try await call(["rm", "-f", id])
        #expect(!FileManager.default.fileExists(atPath: path))

        // A container without extra hosts keeps Apple's own /etc/hosts.
        let plain = try await call(["create", "alpine:3.22", "true"])
        #expect(store.snapshot().containers[plain]?.hostsPath == nil)

        for (arguments, text) in [
            (["--network", "none", "--add-host", "gw:host-gateway"], "host-gateway needs a container network"),
            (["--add-host", "db:10.0.0.5", "-v", directory + ":/etc"], "mounts over /etc or /etc/hosts"),
            (["--add-host", "db:10.0.0.5", "--tmpfs", "/etc/hosts"], "mounts over /etc or /etc/hosts"),
        ] {
            let result = try await docker.run(["create"] + arguments + ["alpine:3.22", "true"])
            #expect(result.code != 0, "\(arguments)")
            #expect(String(decoding: result.stderr, as: UTF8.self).contains(text), "\(arguments)")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.directory + "/hosts").isEmpty)
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

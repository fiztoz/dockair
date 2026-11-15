import Foundation
import Testing

@testable import DockAirCore

@Test func hostnamesAreSingleDNSLabelsCarriedUniquely() throws {
    for name in ["web1", "a", "Db-2", String(repeating: "x", count: 63)] {
        try validateHostname(["Hostname": .string(name)])
    }
    for config: JSON in [
        ["Hostname": "web.example.com"], ["Hostname": "-web"], ["Hostname": "web-"], ["Hostname": "a_b"],
        ["Hostname": .string(String(repeating: "x", count: 64))], ["Domainname": "example.com"],
        ["Hostname": "web", "HostConfig": ["NetworkMode": "none"]],
    ] {
        #expect(throws: APIError.self, "\(config)") { try validateHostname(config) }
    }
    let record = ContainerRecord(
        id: "0123456789abcdef", name: "web", runtimeName: "web", created: nowString(), config: ["Hostname": "web1"],
        platform: "", mounts: [])
    #expect(attachmentHostname(record) == "web1.dockair-0123456789ab.")
    var plain = record
    plain.config = [:]
    #expect(attachmentHostname(plain) == nil)
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func hostnameDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    do {
        // Two containers may share a hostname, as under Docker.
        for name in ["one", "two"] {
            let created = try await docker.run(["create", "--name", name, "-h", "web1", "alpine:3.22", "true"])
            #expect(created.code == 0, "\(String(decoding: created.stderr, as: UTF8.self))")
            let inspect = try await docker.run(["inspect", "-f", "{{.Config.Hostname}}", name])
            #expect(String(decoding: inspect.stdout, as: UTF8.self) == "web1\n")
        }
        for (arguments, text) in [
            (["-h", "web.example.com"], "hostnames must be one DNS label"),
            (["--domainname", "example.com"], "container domain names"),
            (["--network", "none", "-h", "web"], "a hostname with network mode none"),
        ] {
            let result = try await docker.run(["create"] + arguments + ["alpine:3.22", "true"])
            #expect(result.code != 0 && String(decoding: result.stderr, as: UTF8.self).contains(text), "\(arguments)")
        }
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

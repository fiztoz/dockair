import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeExtraHostsTranslatesBothYAMLFormsAndPreservesDualStackEntries() async throws {
    let compose = ProcessRunner(
        binary: try executablePath("docker-compose"),
        environment: ["DOCKER_CONFIG": "/var/empty", "DOCKER_HOST": "unix:///dev/null/disabled.sock"])
    let input = Pipe()
    defer { try? input.fileHandleForReading.close() }
    try input.fileHandleForWriting.write(
        contentsOf: Data(
            """
            services:
              short:
                image: alpine
                extra_hosts:
                  - 'local.test:127.0.0.1'
                  - 'Dual.test=127.0.0.1'
                  - 'Dual.test=[::1]'
                  - 'host.docker.internal=host-gateway'
              mapping:
                image: alpine
                extra_hosts:
                  local.test: 127.0.0.1
                  Dual.test: ['::1', '127.0.0.1']
                  host.docker.internal: host-gateway
            """.utf8))
    try input.fileHandleForWriting.close()
    let model = try await compose.checked(
        ["-p", "extras", "-f", "-", "config", "--format", "json"], stdin: input.fileHandleForReading)
    let services = try ComposeProject(config: model).services
    let entries: JSON = [
        "Dual.test:127.0.0.1", "Dual.test:::1", "host.docker.internal:host-gateway", "local.test:127.0.0.1",
    ]
    #expect(services.count == 2)
    for service in services { #expect(service.config["HostConfig"]["ExtraHosts"] == entries) }
}

@Test func composeExtraHostsRejectsMalformedRecordsAndRequiresANetworkOnlyForHostGateway() throws {
    func config(_ entries: JSON) throws -> JSON {
        let model: JSON = [
            "name": "extras", "services": ["app": ["image": "alpine", "network_mode": "none", "extra_hosts": entries]],
        ]
        return try #require(ComposeProject(config: model.data()).services.first).config
    }
    #expect(try config(.null)["HostConfig"]["ExtraHosts"] == .null)
    #expect(try config([])["HostConfig"]["ExtraHosts"] == .null)
    #expect(try config(["local.test=::1"])["HostConfig"]["ExtraHosts"] == ["local.test:::1"])
    for invalid: JSON in [
        [42], ["local.test": "127.0.0.1"], ["incomplete"], ["=127.0.0.1"], ["bad name=127.0.0.1"],
        ["bad#name=::1"], ["local.test=example.com"], ["local.test="], ["mac.test=host-gateway"],
    ] {
        #expect(throws: APIError.self) { try config(invalid) }
    }
}

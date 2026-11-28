import Foundation
import Testing

@testable import DockAirCore

private func hostSettingsProject(_ settings: JSON, mode: String? = "bridge", pod: Bool = false) throws -> ComposeProject
{
    var app = settings
    app["image"] = "alpine"
    if let mode { app["network_mode"] = .string(mode) } else { app["networks"] = ["dev": nil] }
    let model: JSON = ["name": "hosts", "services": ["app": app], "networks": ["dev": ["name": "hosts_dev"]]]
    return try ComposeProject(config: model.data(), enginePodProject: pod ? "hosts" : nil)
}

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeHostSettingsUseCanonicalScalarListAndNumericYAMLForms() async throws {
    let compose = ProcessRunner(
        binary: try executablePath("docker-compose"),
        environment: ["DOCKER_CONFIG": "/var/empty", "DOCKER_HOST": "unix:///dev/null/disabled.sock"])
    let input = Pipe()
    defer { try? input.fileHandleForReading.close() }
    try input.fileHandleForWriting.write(
        contentsOf: Data(
            """
            services:
              scalar:
                image: alpine
                network_mode: bridge
                hostname: worker-1
                group_add: [0, 4242]
                dns: '2001:0db8:0:0:0:0:0:2'
                dns_search: corp.example
                dns_opt: ['ndots:2', rotate]
              list:
                image: alpine
                network_mode: bridge
                hostname: worker-1
                group_add: ['0', '4242']
                dns: ['2001:db8::2']
                dns_search: [corp.example]
                dns_opt: ['ndots:2', rotate]
            """.utf8))
    try input.fileHandleForWriting.close()
    let data = try await compose.checked(
        ["-p", "hosts", "-f", "-", "config", "--format", "json"], stdin: input.fileHandleForReading)
    let services = try ComposeProject(config: data).services
    try #require(services.count == 2)
    #expect(services[0].config == services[1].config)
    let config = services[0].config
    #expect(config["Hostname"] == "worker-1")
    #expect(config["HostConfig"]["GroupAdd"] == ["0", "4242"])
    #expect(config["HostConfig"]["Dns"] == ["2001:db8::2"])
    #expect(config["HostConfig"]["DnsSearch"] == ["corp.example"])
    #expect(config["HostConfig"]["DnsOptions"] == ["ndots:2", "rotate"])
}

@Test func composeHostSettingsRejectUnrepresentableValuesBeforeProvisioning() throws {
    let baseline = try hostSettingsProject([:]).services[0].config
    let empty: JSON = ["hostname": "", "group_add": [], "dns": [], "dns_opt": [], "dns_search": []]
    #expect(try hostSettingsProject(empty).services[0].config == baseline)
    #expect(try hostSettingsProject(empty, pod: true).services[0].config == baseline)
    for (settings, mode, status, message) in [
        (["hostname": "web.example"], "bridge", 501, "one DNS label"),
        (["hostname": "web"], "none", 501, "network mode none"),
        (["group_add": ["staff"]], "bridge", 501, "named supplemental groups"),
        (["group_add": ["2147483648"]], "bridge", 400, "group IDs"),
        (["group_add": [27]], "bridge", 400, "group_add"),
        (["dns": ["resolver.example"]], "bridge", 400, "invalid DNS address"),
        (["dns": ["fe80::1%en0"]], "bridge", 400, "invalid DNS address"),
        (["dns": ["1.1.1.1\0x"]], "bridge", 400, "invalid DNS address"),
        (["dns": ["1.1.1.1"]], nil, 501, "service DNS network"),
        (["dns_search": ["bad domain"]], nil, 400, "search domain"),
        (["dns_opt": ["rotate\nsearch invalid"]], "bridge", 400, "single tokens"),
        (["dns_opt": "rotate"], "bridge", 400, "dns_opt"),
    ] as [(JSON, String?, Int, String)] {
        do {
            _ = try hostSettingsProject(settings, mode: mode)
            Issue.record("accepted invalid service settings \(settings)")
        } catch let error as APIError {
            #expect(error.status == status && error.message.contains(message))
        }
    }
    for (key, value) in [
        ("hostname", "web"), ("group_add", ["4242"]), ("dns", ["1.1.1.1"]), ("dns_opt", ["rotate"]),
        ("dns_search", ["."]),
    ] as [(String, JSON)] {
        do {
            _ = try hostSettingsProject(.object([key: value]), mode: nil, pod: true)
            Issue.record("pod accepted active option \(key)")
        } catch let error as APIError {
            #expect(error.status == 501 && error.message.contains("pod service app option " + key))
        }
    }
    let managed = try hostSettingsProject(["dns_search": [".", "corp.example"], "dns_opt": ["ndots:2"]], mode: nil)
    let resolver = try resolverContents("192.0.2.1", config: managed.services[0].config)
    #expect(String(decoding: resolver, as: UTF8.self).contains("search . corp.example\noptions ndots:2\n"))
}

@Test func composeHostSettingsReachInspectAndResolverOrderAffectsRecreation() async throws {
    try await withComposeRecreationFixture { _, _, _, _, socket in
        func up(_ dns: JSON) async throws -> JSON {
            let project = try hostSettingsProject([
                "hostname": "build1", "group_add": ["4242"], "dns": dns,
                "dns_search": ["first.example", "second.example"], "dns_opt": ["rotate", "timeout:3"],
            ])
            let engine = ComposeOrchestrator(project: project, socket: socket)
            try await engine.run(.up(wait: true))
            return try await engine.request("/containers/hosts-app-1/json")
        }
        let original = try await up(["2001:0db8::2", "192.0.2.1"])
        #expect(original["Config"]["Hostname"] == "build1")
        let host = original["HostConfig"]
        #expect(host["GroupAdd"] == ["4242"])
        #expect(host["Dns"] == ["2001:db8::2", "192.0.2.1"])
        #expect(
            host["DnsSearch"] == ["first.example", "second.example"] && host["DnsOptions"] == ["rotate", "timeout:3"])
        #expect(try await up(["2001:db8::2", "192.0.2.1"])["Id"] == original["Id"])
        #expect(try await up(["192.0.2.1", "2001:db8::2"])["Id"] != original["Id"])
    }
}

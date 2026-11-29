import Foundation
import Testing

@testable import DockAirCore

/// The Go, Rust and C++ Dev Container images ask for these debugger options. The stock guest
/// runs no seccomp filter, so stock containers and the selected Engine pod both accept them.
@Test func composeDebuggerOptionsWorkOnStockAndInTheSelectedEnginePod() throws {
    let app: JSON = [
        "image": "alpine", "networks": ["dev": [:]], "cap_add": ["SYS_PTRACE"],
        "security_opt": ["seccomp=unconfined"], "init": true,
    ]
    let model: JSON = ["name": "debugger", "services": ["app": app], "networks": ["dev": ["name": "debugger_dev"]]]
    let data = try model.data()
    for project in [try ComposeProject(config: data), try ComposeProject(config: data, enginePodProject: "debugger")] {
        let host = try #require(project.services.first).config["HostConfig"]
        #expect(host["CapAdd"] == ["CAP_SYS_PTRACE"] && host["SecurityOpt"] == ["seccomp=unconfined"])
        #expect(host["Init"] == true)
    }
    var custom = model
    custom["services"]["app"]["security_opt"] = ["apparmor=docker-default"]
    #expect(throws: APIError.self) { try ComposeProject(config: custom.data()) }
}

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeCapabilitiesPreserveTheSwiftNIOSSLCheckoutDropsAfterYAMLMerge() async throws {
    // swift-nio-ssl 03827c1a9fdb, docker/docker-compose.yaml. Its test and shell inherit
    // these two capability drops from the common service. Only the policy is needed here.
    let compose = ProcessRunner(
        binary: try executablePath("docker-compose"),
        environment: ["DOCKER_CONFIG": "/var/empty", "DOCKER_HOST": "unix:///dev/null/disabled.sock"])
    let input = Pipe()
    defer { try? input.fileHandleForReading.close() }
    try input.fileHandleForWriting.write(
        contentsOf: Data(
            """
            services:
              common: &common
                image: alpine
                cap_drop:
                  - CAP_NET_RAW
                  - CAP_NET_BIND_SERVICE
              test:
                <<: *common
                command: /bin/sh -c true
              shell:
                <<: *common
                entrypoint: /bin/sh
                cap_add: [ipc_lock, CAP_CHOWN, CAP_IPC_LOCK]
            """.utf8))
    try input.fileHandleForWriting.close()
    let normalized = try await compose.checked(
        ["-p", "caps", "-f", "-", "config", "--format", "json"], stdin: input.fileHandleForReading)
    let services = try ComposeProject(config: normalized).services
    #expect(Set(services.map(\.name)) == ["common", "shell", "test"])
    for service in services {
        let host = service.config["HostConfig"]
        #expect(host["CapDrop"] == ["CAP_NET_BIND_SERVICE", "CAP_NET_RAW"])
        #expect(host["CapAdd"] == (service.name == "shell" ? ["CAP_CHOWN", "CAP_IPC_LOCK"] : .null))
    }
}

@Test func composeCapabilitiesValidateAliasesAndAllAgainstTheStockRuntimeBeforeCreate() throws {
    func config(_ add: JSON, _ drop: JSON) throws -> JSON {
        let app: JSON = ["image": "alpine", "network_mode": "none", "cap_add": add, "cap_drop": drop]
        let model: JSON = ["name": "caps", "services": ["test": app]]
        return try #require(ComposeProject(config: model.data()).services.first).config["HostConfig"]
    }
    #expect(try config([], []) == config(.null, .null))
    let valid = try config(["ipc_lock", "CAP_CHOWN"], ["all"])
    #expect(valid["CapAdd"] == ["CAP_CHOWN", "CAP_IPC_LOCK"] && valid["CapDrop"] == ["ALL"])
    #expect(try config(["chown", "CAP_IPC_LOCK", "ipc_lock", "chown"], ["ALL", "aLl", "ALL"]) == valid)
    let combined = try config(["all", "ALL"], ["net_raw", "CAP_NET_BIND_SERVICE", "cap_net_raw"])
    #expect(combined["CapAdd"] == ["ALL"] && combined["CapDrop"] == ["CAP_NET_BIND_SERVICE", "CAP_NET_RAW"])
    for invalid: JSON in ["CAP_CHOWN", [true], [""], ["CAP_"], ["CAP_ALL"], ["unknown-capability"]] {
        #expect(throws: APIError.self) { try config(invalid, []) }
        #expect(throws: APIError.self) { try config([], invalid) }
    }
}

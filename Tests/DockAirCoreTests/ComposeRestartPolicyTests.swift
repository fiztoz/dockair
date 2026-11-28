import Foundation
import Testing

@testable import DockAirCore

private func restartPolicy(service: JSON) throws -> JSON {
    var app = service
    app["image"] = "alpine"
    app["network_mode"] = "none"
    let model: JSON = ["name": "policy", "services": ["app": app]]
    return try #require(ComposeProject(config: model.data()).services.first).config["HostConfig"]["RestartPolicy"]
}

@Test func composeRestartPolicyResolvesPrecedenceAndShortSyntax() throws {
    #expect(try restartPolicy(service: [:]) == .null)
    #expect(try restartPolicy(service: ["restart": "always"]) == ["Name": "always"])
    let limited: JSON = ["Name": "on-failure", "MaximumRetryCount": 2]
    #expect(try restartPolicy(service: ["restart": "on-failure:2"]) == limited)
    for (condition, name) in [
        ("none", "no"), ("no", "no"), ("any", "always"), ("always", "always"),
        ("unless-stopped", "unless-stopped"), ("on-failure", "on-failure"),
    ] {
        let policy: JSON = ["condition": .string(condition), "max_attempts": 0]
        let service: JSON = ["restart": "on-failure:2", "deploy": ["restart_policy": policy]]
        #expect(try restartPolicy(service: service) == ["Name": .string(name)])
    }
    let deployed: JSON = ["condition": "on-failure", "max_attempts": 2]
    #expect(try restartPolicy(service: ["restart": "no", "deploy": ["restart_policy": deployed]]) == limited)
    #expect(try restartPolicy(service: ["restart": "always", "deploy": ["restart_policy": [:]]]) == ["Name": ""])
}

@Test func composeRestartPolicyRejectsUnenforceableFieldsAndLimits() throws {
    for policy: JSON in [
        ["delay": "5s"], ["window": "1m0s"], ["condition": "invalid"], ["condition": true],
        ["condition": "any", "max_attempts": 2], ["max_attempts": 2], ["condition": "on-failure", "max_attempts": -1],
        ["condition": "on-failure", "max_attempts": "2"], ["condition": "on-failure", "max_attempts": 2_147_483_648],
    ] {
        #expect(throws: APIError.self) { try restartPolicy(service: ["deploy": ["restart_policy": policy]]) }
    }
    for invalid in ["on-failure:", "on-failure:x", "on-failure:-1", "always:2"] {
        #expect(throws: APIError.self) { try restartPolicy(service: ["restart": .string(invalid)]) }
    }
}

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeRestartPolicyLoadsUpstreamAttachRestart() async throws {
    // docker/compose v5.8.0, internal/e2e/fixtures/attach-restart/compose.yaml.
    let yaml = #"""
        services:
          failing:
            image: alpine
            command: sh -c "sleep 0.1 && echo world && /bin/false"
            deploy:
              restart_policy:
                condition: "on-failure"
                max_attempts: 2
        """#
    let input = Pipe()
    defer { try? input.fileHandleForReading.close() }
    try input.fileHandleForWriting.write(contentsOf: Data(yaml.utf8))
    try input.fileHandleForWriting.close()
    let compose = ProcessRunner(
        binary: try executablePath("docker-compose"),
        environment: ["DOCKER_CONFIG": "/var/empty", "DOCKER_HOST": "unix:///dev/null/disabled.sock"])
    let data = try await compose.checked(
        ["-p", "attach-restart", "-f", "-", "config", "--format", "json"], stdin: input.fileHandleForReading)
    let service = try #require(ComposeProject(config: data).services.first)
    #expect(service.name == "failing")
    #expect(service.config["Cmd"] == ["sh", "-c", "sleep 0.1 && echo world && /bin/false"])
    #expect(service.config["HostConfig"]["RestartPolicy"] == ["Name": "on-failure", "MaximumRetryCount": 2])
}

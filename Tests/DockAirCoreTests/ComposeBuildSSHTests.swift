import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil && (try? executablePath("docker-buildx")) != nil))
func composeBuildSSHMatchesPinnedBakeForMapAndListForms() async throws {
    let work = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: work) }
    let file = URL(fileURLWithPath: work + "/compose.json")
    try privateDirectory(work + "/cli-plugins")
    try FileManager.default.createSymbolicLink(
        atPath: work + "/cli-plugins/docker-buildx", withDestinationPath: try executablePath("docker-buildx"))
    let recipe: [JSON] = [
        ["default", "fake-ssh=./unused", "fake-ssh=./fake_rsa", "named=", "pair=./first key=a,./second"],
        ["default": nil, "fake-ssh": "./fake_rsa", "named": nil, "pair": "./first key=a,./second"],
    ]
    var env = ProcessInfo.processInfo.environment.filter { key, _ in
        !["DOCKER_", "COMPOSE_", "SSH_"].contains(where: key.hasPrefix)
    }
    env["DOCKER_CONFIG"] = work
    env["DOCKER_HOST"] = "unix:///dev/null/disabled.sock"
    let compose = ProcessRunner(binary: try executablePath("docker-compose"), environment: env)
    let args = ["-f", file.path, "-p", "ssh-options"]
    for grants in recipe {
        let input: JSON = ["services": ["app": ["build": ["context": ".", "ssh": grants]]]]
        try input.data().write(to: file)
        let config = try await compose.checked(args + ["config", "--format", "json"])
        let plan = try JSON.decode(try await compose.checked(args + ["build", "--print"]))
        let expected = plan["target"]["app"]["ssh"].strings
        #expect(
            expected == [
                "default", "fake-ssh=" + work + "/fake_rsa", "named", "pair=" + work + "/first key=a,./second",
            ])
        let service = try #require(try ComposeProject(config: config).services.first)
        let build = try #require(service.build)
        let arguments = build.arguments(image: service.image)
        let actual = zip(arguments, arguments.dropFirst()).compactMap { $0.0 == "--ssh" ? $0.1 : nil }
        #expect(actual == expected)
        var permissions = Set<String>()
        let target = try build.bakeTarget(tags: [], names: [:], grants: &permissions)
        #expect(target["ssh"].strings == expected)
        #expect(permissions.contains("ssh"))
        #expect(
            permissions.isSuperset(of: [
                "fs.read=" + work + "/fake_rsa", "fs.read=" + work + "/first key=a", "fs.read=./second",
            ]))
        #expect(service.fileGrants.isEmpty && service.config["HostConfig"]["Mounts"] == .null)
    }
}

@Test func composeBuildSSHRejectsMalformedGrantsAndKeepsBuildInputsDistinct() throws {
    let recipe: JSON = ["context": "/project"]
    let plain = try ComposeBuild(recipe, servicePlatform: "", secrets: [:])
    #expect(!plain.arguments(image: "proof").contains("--ssh"))
    for malformed: JSON in ["default", ["id": "/dummy"], [42], [""], ["id=a\0b"]] {
        var input = recipe
        input["ssh"] = malformed
        #expect(throws: APIError.self) { try ComposeBuild(input, servicePlatform: "", secrets: [:]) }
    }
    var input = recipe
    input["ssh"] = ["default"]
    let agent = try ComposeBuild(input, servicePlatform: "", secrets: [:])
    #expect(!plain.hasSameInputs(as: agent))
    input["ssh"] = ["default=/unused"]
    #expect(try !agent.hasSameInputs(as: ComposeBuild(input, servicePlatform: "", secrets: [:])))
}

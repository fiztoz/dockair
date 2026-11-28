import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_FILE_GRANTS"] == "1"))
func nativeDockAirComposeFileGrants() async throws {
    let runtime = try await NativeRuntime()
    _ = try await runtime.image("alpine:3.22")
    let before = try await capturePhase2Profile(runtime)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    let work = try temporaryDirectory()
    let project = "grants-" + String(newID().prefix(10))
    let app = project + "-app-1"
    let peer = project + "-peer-1"
    let first = Data(newID().utf8)
    let second = Data(newID().utf8)
    let secret = URL(fileURLWithPath: work + "/secret")
    let config = URL(fileURLWithPath: work + "/settings")
    let yaml = URL(fileURLWithPath: work + "/compose.yaml")
    func writeProject(settings: String, secretMode: String? = "0444") throws {
        let grant = secretMode.map { "[{source: db-token, mode: \($0)}]" } ?? "[db-token]"
        try Data(
            """
            services:
              app:
                image: alpine:3.22
                pull_policy: never
                network_mode: none
                command: ["sleep", "600"]
                secrets: \(grant)
                configs:
                  - source: settings
                    target: /etc/granted.conf
                    mode: 0444
              peer:
                image: alpine:3.22
                pull_policy: never
                network_mode: none
                command: ["sleep", "600"]
            secrets:
              db-token: {file: ./secret}
            configs:
              settings: {file: ./\(settings)}
            """.utf8
        ).write(to: yaml)
    }
    try writeProject(settings: "settings", secretMode: nil)
    try Data("config-one".utf8).write(to: config)
    let state = work + "/state"
    let socket = work + "/docker.sock"
    let endpoint = ["--socket", socket, "--data-dir", state]
    let client = work + "/client"
    try privateDirectory(client + "/cli-plugins")
    try FileManager.default.createSymbolicLink(
        atPath: client + "/cli-plugins/docker-compose",
        withDestinationPath: try executablePath("docker-compose"))
    var env = ProcessInfo.processInfo.environment.filter {
        !["DOCKER_", "DOCKAIR_", "COMPOSE_"].contains(where: $0.key.hasPrefix)
    }
    env["DOCKER_CONFIG"] = client
    env["DOCKER_HOST"] = "unix://" + socket
    env["DOCKAIR_DEFAULT_NETWORK_ANCHOR"] = "0"
    let cli = ProcessRunner(binary: binary, environment: env)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: env)
    let compose = ["compose", "--socket", socket, "-p", project, "-f", yaml.path]
    let up = compose + ["up", "-d", "--wait"]
    let down = compose + ["down"]
    func inspect() async throws -> [String] {
        let metadata = try await docker.checked(["inspect", app, peer])
        try #require(metadata.range(of: first) == nil && metadata.range(of: second) == nil)
        let snapshot = try Data(contentsOf: URL(fileURLWithPath: state + "/state.json"))
        try #require(snapshot.range(of: first) == nil && snapshot.range(of: second) == nil)
        let containers = try JSON.decode(metadata).array
        try #require(containers.count == 2)
        let mounts = containers[0]["Mounts"].array
        try #require(Set(mounts.map { $0["Destination"].string }) == ["/run/secrets/db-token", "/etc/granted.conf"])
        try #require(mounts.allSatisfy { $0["Type"].string == "bind" && $0["RW"] == .bool(false) })
        try #require(containers[1]["Mounts"].array.isEmpty)
        return containers.map { $0["Id"].string }
    }
    _ = try await cli.checked(["start"] + endpoint)
    do {
        let missing = try await cli.run(up)
        try #require(
            missing.code != 0 && String(decoding: missing.stderr, as: UTF8.self).contains("existing regular file"))
        try #require(
            try await docker.checked(["ps", "-aq"]).isEmpty && !FileManager.default.fileExists(atPath: secret.path))
        try first.write(to: secret)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: secret.path)
        for mode in [nil, "0400"] as [String?] {
            try writeProject(settings: "settings", secretMode: mode)
            let denied = try await cli.run(up)
            try #require(denied.code != 0 && denied.stderr.range(of: first) == nil)
            try #require(try await docker.checked(["ps", "-aq"]).isEmpty)
        }
        try writeProject(settings: "settings")
        _ = try await cli.checked(up, timeout: .seconds(120))
        let ids = try await inspect()
        let secretPath = "/run/secrets/db-token"
        let configPath = "/etc/granted.conf"
        try #require(try await docker.checked(["exec", app, "cat", secretPath]) == first)
        try #require(try await docker.checked(["exec", app, "cat", configPath]) == Data("config-one".utf8))
        try #require(try await docker.checked(["exec", "--user", "65534:65534", app, "cat", secretPath]) == first)
        let attributes = try FileManager.default.attributesOfItem(atPath: secret.path)
        try #require((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        for path in [secretPath, configPath] {
            let result = try await docker.run(["exec", app, "sh", "-c", "printf forbidden >> \"$1\"", "--", path])
            try #require(
                result.code != 0
                    && String(decoding: result.stderr + result.stdout, as: UTF8.self).localizedCaseInsensitiveContains(
                        "read-only")
            )
            _ = try await docker.checked(["exec", peer, "test", "!", "-e", path])
        }
        let edit = try FileHandle(forWritingTo: config)
        try edit.truncate(atOffset: 0)
        try edit.write(contentsOf: Data("config-two".utf8))
        try edit.close()
        _ = try await cli.checked(up)
        try #require(try await inspect() == ids)
        try #require(try await docker.checked(["exec", app, "cat", configPath]) == Data("config-two".utf8))
        try second.write(to: secret, options: .atomic)
        _ = try await cli.checked(up, timeout: .seconds(120))
        let rotated = try await inspect()
        try #require(rotated[0] != ids[0] && rotated[1] == ids[1])
        try #require(try await docker.checked(["exec", app, "cat", secretPath]) == second)
        try Data("config-three".utf8).write(to: URL(fileURLWithPath: work + "/alternate"))
        try writeProject(settings: "alternate")
        _ = try await cli.checked(up, timeout: .seconds(120))
        let changed = try await inspect()
        try #require(changed[0] != rotated[0] && changed[1] == ids[1])
        try #require(try await docker.checked(["exec", app, "cat", configPath]) == Data("config-three".utf8))
        try FileManager.default.removeItem(at: secret)
        _ = try await cli.checked(down, timeout: .seconds(90))
        try #require(try await docker.checked(["ps", "-aq"]).isEmpty)
    } catch {
        do { _ = try await cli.checked(down, timeout: .seconds(90)) } catch {
            Issue.record("Compose file-grant cleanup failed: \(error)")
        }
        _ = try await cli.checked(["stop"] + endpoint)
        if try await capturePhase2Profile(runtime) == before { try FileManager.default.removeItem(atPath: work) }
        throw error
    }
    _ = try await cli.checked(["stop"] + endpoint)
    try #require(try await capturePhase2Profile(runtime) == before, "Retained fixture \(work)")
    try FileManager.default.removeItem(atPath: work)
}

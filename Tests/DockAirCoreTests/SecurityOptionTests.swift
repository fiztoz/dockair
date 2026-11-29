import Foundation
import Testing

@testable import DockAirCore

@Test func noNewPrivilegesFollowsMobyParsing() throws {
    for (options, enabled) in [
        (["no-new-privileges"], true), (["no-new-privileges:true"], true), (["no-new-privileges=1"], true),
        (["no-new-privileges=false"], false), (["no-new-privileges", "no-new-privileges=false"], false),
        (["label=disable"], false), (["label:disable"], false), (["no-new-privileges", "label=disable"], true),
        (["seccomp=unconfined", "seccomp:unconfined", "apparmor=unconfined", "apparmor:unconfined"], false),
        (["seccomp=unconfined", "no-new-privileges"], true), ([], false),
    ] as [([String], Bool)] {
        #expect(try noNewPrivileges(["SecurityOpt": .strings(options)]) == enabled, "\(options)")
    }
    for option in [
        "seccomp={\"defaultAction\":\"SCMP_ACT_ERRNO\"}", "seccomp=builtin", "seccomp=unconfined:more",
        "apparmor=docker-default", "label=user:guest", "label=disable:more", "no-new-privileges=maybe",
    ] {
        #expect(throws: APIError.self, "\(option)") { try noNewPrivileges(["SecurityOpt": [.string(option)]]) }
    }
}

/// Mattermost's compose file sets `security_opt: no-new-privileges:true` on both services.
@Test(.enabled(if: (try? executablePath("docker")) != nil))
func noNewPrivilegesDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: FixtureRuntime()), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    do {
        let created = try await docker.run([
            "create", "--security-opt", "no-new-privileges:true", "alpine:3.22", "true",
        ])
        let stderr = String(decoding: created.stderr, as: UTF8.self)
        #expect(created.code == 0, "\(stderr)")
        #expect(stderr.contains("WARNING: Apple Container 1.7.1 does not enforce no-new-privileges"), "\(stderr)")
        let quiet = try await docker.run(["create", "--security-opt", "no-new-privileges=false", "alpine:3.22", "true"])
        #expect(quiet.code == 0 && !String(decoding: quiet.stderr, as: UTF8.self).contains("WARNING"))
        let unlabeled = try await docker.run(["create", "--security-opt", "label=disable", "alpine:3.22", "true"])
        try #require(unlabeled.code == 0 && !String(decoding: unlabeled.stderr, as: UTF8.self).contains("WARNING"))
        let id = String(decoding: unlabeled.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let requested = try JSON.decode(try await docker.checked(["inspect", id])).array.first
        #expect(requested?["HostConfig"]["SecurityOpt"].strings == ["label=disable"])
        // The Go, Rust and C++ Dev Container images ask for this; the stock guest has no filter.
        let unconfined = try await docker.run([
            "create", "--security-opt", "seccomp=unconfined", "--security-opt", "apparmor=unconfined", "alpine:3.22",
            "true",
        ])
        #expect(unconfined.code == 0 && !String(decoding: unconfined.stderr, as: UTF8.self).contains("WARNING"))
        let refused = try await docker.run([
            "create", "--security-opt", "apparmor=docker-default", "alpine:3.22", "true",
        ])
        #expect(refused.code != 0)
        #expect(String(decoding: refused.stderr, as: UTF8.self).contains("security option apparmor=docker-default"))
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

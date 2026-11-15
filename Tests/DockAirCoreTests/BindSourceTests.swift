import Foundation
import Testing

@testable import DockAirCore

@Test func bindSourcesAreCreatedOnlyWhenMobyWould() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory + "/state")
    func mounts(_ mounts: [JSON]) throws -> [ResolvedMount] {
        try store.resolveMounts(["HostConfig": ["Mounts": .array(mounts)]]).0
    }
    let created = try mounts([
        [
            "Type": "bind", "Source": .string(directory + "/asked/a"), "Target": "/a",
            "BindOptions": ["CreateMountpoint": true],
        ]
    ])
    #expect(created.first?.source == URL(fileURLWithPath: directory + "/asked/a").resolvingSymlinksInPath().path)
    var info = stat()
    #expect(
        stat(directory + "/asked/a", &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_mode & 0o777 == 0o755)

    // `--mount` without CreateMountpoint keeps Moby's existence check.
    #expect(throws: APIError.self) {
        try mounts([["Type": "bind", "Source": .string(directory + "/absent"), "Target": "/b"]])
    }
    #expect(!FileManager.default.fileExists(atPath: directory + "/absent"))
    // Other bind options remain unsupported.
    #expect(throws: APIError.self) {
        try mounts([
            [
                "Type": "bind", "Source": .string(directory + "/asked"), "Target": "/c",
                "BindOptions": ["CreateMountpoint": true, "Propagation": "rshared"],
            ]
        ])
    }
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func bindSourceCreationDockerClient() async throws {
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
    do {
        // `-v` creates a missing source directory, as Compose's short syntax expects.
        let made = try await docker.run(["create", "-v", directory + "/data/app:/data", "alpine:3.22", "true"])
        #expect(made.code == 0, "\(String(decoding: made.stderr, as: UTF8.self))")
        var info = stat()
        #expect(stat(directory + "/data/app", &info) == 0 && info.st_mode & 0o777 == 0o755)
        let id = String(decoding: made.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(
            store.snapshot().containers[id]?.mounts.first?.source
                == URL(fileURLWithPath: directory + "/data/app").resolvingSymlinksInPath().path)

        // `--mount` keeps Moby's error, and a rejected create leaves nothing behind.
        let refused = try await docker.run([
            "create", "--mount", "type=bind,src=\(directory)/absent,dst=/x", "alpine:3.22", "true",
        ])
        #expect(refused.code != 0)
        #expect(
            String(decoding: refused.stderr, as: UTF8.self).contains(
                "invalid mount config for type \"bind\": bind source path does not exist: \(directory)/absent"))
        let duplicate = try await docker.run([
            "create", "-v", directory + "/later:/data", "-v", directory + "/other:/data", "alpine:3.22", "true",
        ])
        #expect(duplicate.code != 0)
        for path in ["/absent", "/later", "/other"] {
            #expect(!FileManager.default.fileExists(atPath: directory + path), "\(path)")
        }
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

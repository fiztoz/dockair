import Foundation
import Testing

@testable import DockAirCore

@Test func undecidedVolumesBecomeExt4UnderImageDeclaredPaths() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    _ = try store.createVolume(name: "pgdata")
    #expect(store.snapshot().undecidedVolumes == ["pgdata"])
    // postgres 18 declares /var/lib/postgresql; Compose files mount its data subdirectory.
    let (mounts, created) = try store.resolveMounts(
        ["HostConfig": ["Binds": ["pgdata:/var/lib/postgresql/data"]]], imageVolumes: ["/var/lib/postgresql/"])
    #expect(created.isEmpty)
    let mount = try #require(mounts.first)
    #expect(mount.filesystem == "ext4")
    #expect(mount.source == store.directory + "/volumes/pgdata/data.ext4")
    #expect(!FileManager.default.fileExists(atPath: store.directory + "/volumes/pgdata/_data"))
    let attributes = try FileManager.default.attributesOfItem(atPath: mount.source)
    #expect((attributes[.size] as? NSNumber)?.uint64Value ?? 0 >= automaticVolumeSize)
    let saved = try JSONDecoder().decode(
        Snapshot.self, from: Data(contentsOf: URL(fileURLWithPath: directory + "/state.json")))
    #expect(saved.undecidedVolumes.isEmpty)
    #expect(saved.volumes["pgdata"]?["Options"] == ["type": "ext4", "size": "64G"])
    #expect(saved.volumes["pgdata"]?["Mountpoint"].string == mount.source)

    // A volume first mounted elsewhere keeps its shared directory for good.
    _ = try store.createVolume(name: "shared")
    #expect(try store.resolveMounts(["HostConfig": ["Binds": ["shared:/srv"]]]).0.first?.filesystem == nil)
    #expect(store.snapshot().undecidedVolumes.isEmpty)
    #expect(
        try store.resolveMounts(
            ["HostConfig": ["Binds": ["shared:/var/lib/mysql"]]], imageVolumes: ["/var/lib/mysql"]
        ).0.first?.filesystem == nil)

    // `type=directory` opts out; a volume created implicitly by its first mount is decided by it.
    let (opted, _) = try store.createVolume(name: "opted", options: ["type": "directory"])
    #expect(opted["Options"] == ["type": "directory"] && opted["Mountpoint"].string.hasSuffix("/_data"))
    #expect(
        try store.resolveMounts(["HostConfig": ["Binds": ["opted:/data/db"]]], imageVolumes: ["/data/db"]).0.first?
            .filesystem == nil)
    let implicit = try store.resolveMounts(
        ["HostConfig": ["Binds": ["mongo:/data/db"]]], imageVolumes: ["/data/db", "/data/configdb"])
    #expect(implicit.1 == ["mongo"] && implicit.0.first?.filesystem == "ext4")

    // A directory that already holds files is never replaced.
    let (filled, _) = try store.createVolume(name: "filled")
    try Data("keep".utf8).write(to: URL(fileURLWithPath: filled["Mountpoint"].string + "/file"))
    #expect(
        try store.resolveMounts(["HostConfig": ["Binds": ["filled:/data/db"]]], imageVolumes: ["/data/db"]).0.first?
            .filesystem == nil)
    #expect(FileManager.default.fileExists(atPath: filled["Mountpoint"].string + "/file"))
}

@Test func stateWithoutUndecidedVolumesDecodes() throws {
    let legacy = Data(#"{"Schema":1,"Containers":{},"Volumes":{},"Networks":{}}"#.utf8)
    #expect(try JSONDecoder().decode(Snapshot.self, from: legacy).undecidedVolumes.isEmpty)
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func automaticVolumesDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    var database = fixtureImage
    database["configuration"]["name"] = "docker.io/library/database:1"
    database["variants"] = [
        [
            "platform": ["os": "linux", "architecture": "arm64"], "size": 1,
            "config": [
                "config": ["Cmd": ["serve"], "Volumes": ["/var/lib/database": [:]]],
                "rootfs": ["type": "layers", "diff_ids": []],
            ],
        ]
    ]
    await runtime.addImage(database)
    await runtime.setImageLookupOverrides(["database:1": database])
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    func run(_ arguments: [String]) async throws -> (code: Int32, out: String, err: String) {
        let result = try await docker.run(arguments)
        return (
            result.code, String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
            String(decoding: result.stderr, as: UTF8.self)
        )
    }
    do {
        #expect(try await run(["volume", "create", "data"]).code == 0)
        #expect(try await run(["volume", "inspect", "-f", "{{json .Options}}", "data"]).out == "{}")
        let first = try await run(["create", "--name", "db-old", "-v", "data:/var/lib/database", "database:1"])
        #expect(first.code == 0, "\(first.err)")
        #expect(
            try await run(["volume", "inspect", "-f", "{{json .Options}}", "data"]).out
                == #"{"size":"64G","type":"ext4"}"#)

        // Compose's recreate creates the replacement while the old container still exists.
        let second = try await run(["create", "--name", "db-new", "-v", "data:/var/lib/database", "database:1"])
        #expect(second.code == 0, "\(second.err)")
        #expect(try await run(["start", "db-old"]).code == 0)
        let refused = try await run(["start", "db-new"])
        #expect(refused.code != 0)
        #expect(
            refused.err.contains(
                "ext4 volume data is in use by running container db-old; stop it before starting db-new"),
            "\(refused.err)")
        #expect(try await run(["stop", "-t", "0", "db-old"]).code == 0)
        #expect(try await run(["start", "db-new"]).code == 0)
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

/// Valkey and Redis declare no VOLUME but `chown` their WORKDIR, `/data`, so a named volume
/// mounted exactly there becomes ext4; one mounted below it, or without a WORKDIR, does not.
@Test func undecidedVolumesBecomeExt4AtTheImageWorkingDirectory() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    for name in ["redisdata", "below", "unset"] { _ = try store.createVolume(name: name) }
    #expect(
        try store.resolveMounts(["HostConfig": ["Binds": ["redisdata:/data"]]], imageWorkingDirectory: "/data/").0
            .first?.filesystem == "ext4")
    #expect(
        try store.resolveMounts(["HostConfig": ["Binds": ["below:/data/cache"]]], imageWorkingDirectory: "/data").0
            .first?.filesystem == nil)
    #expect(
        try store.resolveMounts(["HostConfig": ["Binds": ["unset:/data"]]]).0.first?.filesystem == nil)
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func workingDirectoryVolumeDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.addImage([
        "configuration": [
            "name": "docker.io/library/valkeyish:1", "creationDate": "2026-09-08T00:00:00Z",
            "descriptor": ["digest": .string("sha256:" + String(repeating: "7", count: 64))],
        ],
        "variants": [
            [
                "platform": ["os": "linux", "architecture": "arm64"], "size": 10,
                "config": ["config": ["WorkingDir": "/data", "Cmd": ["valkey-server"]], "rootfs": ["type": "layers"]],
            ]
        ],
    ])
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    do {
        #expect(try await docker.run(["volume", "create", "redisdata"]).code == 0)
        let created = try await docker.run(["create", "-v", "redisdata:/data", "docker.io/library/valkeyish:1"])
        #expect(created.code == 0, "\(String(decoding: created.stderr, as: UTF8.self))")
        let options = try await docker.run(["volume", "inspect", "-f", "{{json .Options}}", "redisdata"])
        #expect(String(decoding: options.stdout, as: UTF8.self) == "{\"size\":\"64G\",\"type\":\"ext4\"}\n")
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

/// Paperless-ngx's broker: the official image's entrypoint `chown`s `/data` and exits when
/// that fails, as it did on a shared host directory.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeWorkingDirectoryVolume() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let name = "dockair-workdir-" + newID().prefix(10)
    @Sendable func cleanup() async {
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
    }
    do {
        _ = try await docker.run(["volume", "create", String(name)])
        let started = try await docker.run(
            ["run", "-d", "--name", String(name), "-v", String(name) + ":/data", "valkey/valkey:9-alpine"],
            timeout: .seconds(300))
        #expect(started.code == 0, "\(String(decoding: started.stderr, as: UTF8.self))")
        try await eventually {
            String(decoding: try await docker.run(["exec", String(name), "valkey-cli", "ping"]).stdout, as: UTF8.self)
                == "PONG\n"
        }
        let owner = try await docker.run(["exec", String(name), "stat", "-c", "%U", "/data"])
        #expect(String(decoding: owner.stdout, as: UTF8.self) == "valkey\n")
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}

/// Dev Containers names Feature volumes after its 52-character `${devcontainerId}`, and Moby's
/// local driver sets no length limit, so 72-character names must work. Networks keep 63.
@Test func volumeNamesFollowMobyBeyondSixtyThreeCharacters() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let dind = "dind-var-lib-docker-" + String(repeating: "0a1b2c3d", count: 6) + "4e5f"
    #expect(dind.count == 72)
    let (volume, created) = try store.createVolume(name: dind)
    #expect(created && volume["Name"].string == dind)
    let bind = dind + ":/var/lib/docker"
    let (mounts, _) = try store.resolveMounts(["HostConfig": ["Binds": [.string(bind)]]])
    #expect(mounts.first?.name == dind)
    _ = try store.createVolume(name: String(repeating: "v", count: volumeNameLimit))
    for name in [dind, String(repeating: "v", count: volumeNameLimit)] {
        try store.removeVolume(name)
        #expect(store.snapshot().volumes[name] == nil)
    }
    #expect(throws: APIError.self) { try store.createVolume(name: String(repeating: "v", count: volumeNameLimit + 1)) }
    func project(volume: String, network: String) throws -> ComposeProject {
        let model: JSON = [
            "name": "demo", "volumes": ["v": ["name": .string(volume)]], "networks": ["n": ["name": .string(network)]],
            "services": [
                "app": [
                    "image": "alpine", "networks": ["n": [:]],
                    "volumes": [["type": "volume", "source": "v", "target": "/v"]],
                ]
            ],
        ]
        return try ComposeProject(config: model.data())
    }
    #expect(try project(volume: dind, network: "net").volumes["v"] == dind)
    #expect(throws: APIError.self) { try project(volume: dind, network: String(repeating: "n", count: 64)) }
}

/// The Dev Containers docker-in-docker Feature mounts a named volume at /var/lib/docker.
@Test func undecidedVolumesBecomeExt4AtTheInnerDockerStorage() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let (mounts, created) = try store.resolveMounts([
        "HostConfig": ["Mounts": [["Type": "volume", "Source": "dind-var-lib-docker-x", "Target": "/var/lib/docker"]]]
    ])
    #expect(created == ["dind-var-lib-docker-x"])
    #expect(mounts.first?.filesystem == "ext4")
    // Other undeclared paths keep the shared directory.
    let (shared, _) = try store.resolveMounts([
        "HostConfig": ["Mounts": [["Type": "volume", "Source": "cache", "Target": "/var/lib/docker-cache"]]]
    ])
    #expect(shared.first?.filesystem == nil)
}

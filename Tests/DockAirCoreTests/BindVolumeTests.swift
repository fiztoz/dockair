import Foundation
import Testing

@testable import DockAirCore

private func binds(_ binds: [String]) -> JSON { ["HostConfig": ["Binds": .strings(binds)]] }
/// DockAir resolves bind sources (`/var/folders` is `/private/var/folders`).
private func real(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }

/// Immich, Supabase and Mattermost keep PostgreSQL data on bind mounts, which VirtioFS cannot
/// give Linux owners. A new or empty folder at an image VOLUME path holds an ext4 disk instead.
@Test func databaseBindMountsBecomeExt4WhenTheirFolderIsNewOrEmpty() throws {
    let directory = real(try temporaryDirectory())
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory + "/state")
    let volumes = ["/var/lib/postgresql/data"]

    // A missing folder is created and backed by a sparse disk; inspect still shows the folder.
    let created = directory + "/postgres"
    let (first, _) = try store.resolveMounts(binds([created + ":/var/lib/postgresql/data"]), imageVolumes: volumes)
    let mount = try #require(first.first)
    #expect(mount.filesystem == "ext4" && mount.source == created + "/" + bindVolumeDiskName)
    #expect(mount.docker["Source"].string == created && mount.docker["Type"].string == "bind")
    let size = try FileManager.default.attributesOfItem(atPath: mount.source)[.size] as? NSNumber
    #expect((size?.uint64Value ?? 0) >= automaticVolumeSize)

    // The same folder later reuses its disk rather than formatting another.
    let inode = try FileManager.default.attributesOfItem(atPath: mount.source)[.systemFileNumber] as? NSNumber
    let (again, _) = try store.resolveMounts(binds([created + ":/var/lib/postgresql/data"]), imageVolumes: volumes)
    #expect(again.first?.source == mount.source)
    #expect(try FileManager.default.attributesOfItem(atPath: mount.source)[.systemFileNumber] as? NSNumber == inode)

    // At or above the declared path, and with only Finder's .DS_Store, the folder is still new.
    for (folder, target) in [("above", "/var/lib/postgresql"), ("finder", "/var/lib/postgresql/data")] {
        try FileManager.default.createDirectory(atPath: directory + "/" + folder, withIntermediateDirectories: false)
        if folder == "finder" { FileManager.default.createFile(atPath: directory + "/finder/.DS_Store", contents: nil) }
        let (mounts, _) = try store.resolveMounts(
            binds([directory + "/" + folder + ":" + target]), imageVolumes: volumes)
        #expect(mounts.first?.filesystem == "ext4", "\(folder)")
    }
    // Below a declared parent (postgres 18 declares /var/lib/postgresql).
    let (below, _) = try store.resolveMounts(
        binds([directory + "/below:/var/lib/postgresql/data"]), imageVolumes: ["/var/lib/postgresql"])
    #expect(below.first?.filesystem == "ext4")

    // Existing files are never hidden, and other paths stay plain binds.
    try FileManager.default.createDirectory(atPath: directory + "/filled", withIntermediateDirectories: false)
    FileManager.default.createFile(atPath: directory + "/filled/PG_VERSION", contents: Data("17".utf8))
    for (folder, target) in [("filled", "/var/lib/postgresql/data"), ("code", "/app")] {
        let (mounts, _) = try store.resolveMounts(
            binds([directory + "/" + folder + ":" + target]), imageVolumes: volumes)
        #expect(mounts.first?.filesystem == nil && mounts.first?.source == directory + "/" + folder, "\(folder)")
    }
    #expect(FileManager.default.fileExists(atPath: directory + "/filled/PG_VERSION"))
    #expect(!FileManager.default.fileExists(atPath: directory + "/code/" + bindVolumeDiskName))

    // A disk replaced by a symlink is refused.
    try FileManager.default.removeItem(atPath: mount.source)
    try FileManager.default.createSymbolicLink(atPath: mount.source, withDestinationPath: "/etc/hosts")
    #expect(throws: APIError.self) {
        try store.resolveMounts(binds([created + ":/var/lib/postgresql/data"]), imageVolumes: volumes)
    }
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func databaseBindMountDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.addImage([
        "configuration": [
            "name": "docker.io/library/postgresish:1", "creationDate": "2026-09-08T00:00:00Z",
            "descriptor": ["digest": .string("sha256:" + String(repeating: "8", count: 64))],
        ],
        "variants": [
            [
                "platform": ["os": "linux", "architecture": "arm64"], "size": 10,
                "config": [
                    "config": ["Volumes": ["/var/lib/postgresql/data": [:]], "Cmd": ["postgres"]],
                    "rootfs": ["type": "layers"],
                ],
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
        let folder = real(directory) + "/pgdata"
        let created = try await docker.run([
            "create", "--name", "db", "-v", folder + ":/var/lib/postgresql/data", "docker.io/library/postgresish:1",
        ])
        #expect(created.code == 0, "\(String(decoding: created.stderr, as: UTF8.self))")
        let inspect = try await docker.run(["inspect", "-f", "{{range .Mounts}}{{.Type}} {{.Source}}{{end}}", "db"])
        #expect(String(decoding: inspect.stdout, as: UTF8.self) == "bind \(folder)\n")
        #expect(FileManager.default.fileExists(atPath: folder + "/" + bindVolumeDiskName))
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeDatabaseBindMount() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    try await ensureNativeImage(runtime, "postgres:17.6-alpine")
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let folder = directory + "/postgres"
    @Sendable func cleanup() async {
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
    }
    func command(_ args: [String]) async throws -> String {
        let result = try await docker.run(args, timeout: .seconds(120))
        try #require(result.code == 0, "\(args): \(String(decoding: result.stdout + result.stderr, as: UTF8.self))")
        return String(decoding: result.stdout, as: UTF8.self)
    }
    func ready(_ name: String) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while (try await docker.run(["exec", name, "pg_isready", "-U", "postgres"])).code != 0 {
            guard ContinuousClock.now < deadline else { throw APIError(500, "postgres did not become ready") }
            try await Task.sleep(for: .milliseconds(500))
        }
    }
    do {
        for (index, sql) in [
            "create table proof(value text); insert into proof values ('kept')", "select value from proof",
        ]
        .enumerated() {
            let name = "dockair-pgbind-\(index)-" + newID().prefix(8)
            _ = try await command([
                "run", "-d", "--name", name, "-e", "POSTGRES_PASSWORD=proof", "-v",
                folder + ":/var/lib/postgresql/data",
                "postgres:17.6-alpine",
            ])
            try await ready(name)
            let output = try await command(["exec", name, "psql", "-U", "postgres", "-tAc", sql])
            if index == 1 { #expect(output.contains("kept")) }
            _ = try await command(["rm", "-f", name])
        }
        let entries = try FileManager.default.contentsOfDirectory(atPath: folder)
        #expect(entries == [bindVolumeDiskName])
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}

/// Mattermost's image declares `/mattermost/config` as a VOLUME owned by its non-root user, and
/// its compose file binds an empty folder there. A new disk takes that directory's owner and
/// mode, but no image content: Moby never copies content into a bind mount.
@Test(.enabled(if: (try? executablePath("docker")) != nil))
func databaseBindDiskTakesTheImageDirectoryOwnerDockerClient() async throws {
    let directory = URL(fileURLWithPath: try temporaryDirectory()).resolvingSymlinksInPath().path
    defer { try? FileManager.default.removeItem(atPath: directory) }
    try imageRootfs(directory + "/rootfs.ext4")
    let runtime = FixtureRuntime()
    await runtime.setRootFilesystem(directory + "/rootfs.ext4")
    await runtime.addImage([
        "configuration": [
            "name": "docker.io/library/appish:1", "creationDate": "2026-09-08T00:00:00Z",
            "descriptor": ["digest": .string("sha256:" + String(repeating: "9", count: 64))],
        ],
        "variants": [
            [
                "platform": ["os": "linux", "architecture": "arm64"], "size": 10,
                "config": ["config": ["Volumes": ["/var/lib/db": [:]], "Cmd": ["app"]], "rootfs": ["type": "layers"]],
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
        let folder = directory + "/config"
        let created = try await docker.run(["create", "-v", folder + ":/var/lib/db", "docker.io/library/appish:1"])
        #expect(created.code == 0, "\(String(decoding: created.stderr, as: UTF8.self))")
        let tree = try ImageTree(rootfs: folder + "/" + bindVolumeDiskName)
        let entries = try #require(try tree.entries(at: "/"))
        #expect(entries.first?.uid == 999 && entries.first?.gid == 998 && entries.first?.mode == 0o700)
        #expect(entries.count == 1, "\(entries.map(\.path))")
        #expect(!store.snapshot().pristineVolumes.contains(folder + "/" + bindVolumeDiskName))
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeBindDiskIsWritableByTheImageUser() async throws {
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
    @Sendable func cleanup() async {
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
    }
    do {
        // redis declares VOLUME /data owned by redis (999); run directly as that user.
        let result = try await docker.run(
            [
                "run", "--rm", "--user", "999", "-v", directory + "/redisdata:/data", "--entrypoint", "sh",
                "redis:7.4-alpine", "-c", "touch /data/written && stat -c '%u %a' /data",
            ], timeout: .seconds(300))
        #expect(
            String(decoding: result.stdout, as: UTF8.self) == "999 755\n",
            "\(String(decoding: result.stdout + result.stderr, as: UTF8.self))")
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}

/// `supabase/postgres` declares no VOLUME but sets `PGDATA=/var/lib/postgresql/data`.
@Test func pgdataCountsAsAnImageDataPath() {
    #expect(
        imageDataPaths(["Env": ["PATH=/bin", "PGDATA=/var/lib/postgresql/data"]]) == ["/var/lib/postgresql/data"])
    #expect(Set(imageDataPaths(["Volumes": ["/data": [:]], "Env": ["PGDATA=/srv/pg"]])) == ["/data", "/srv/pg"])
    #expect(imageDataPaths(["Env": ["PGDATA=relative"]]).isEmpty)
    #expect(imageDataPaths([:]).isEmpty)
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func pgdataBindMountDockerClient() async throws {
    let directory = URL(fileURLWithPath: try temporaryDirectory()).resolvingSymlinksInPath().path
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.addImage([
        "configuration": [
            "name": "docker.io/library/supabaseish:1", "creationDate": "2026-09-08T00:00:00Z",
            "descriptor": ["digest": .string("sha256:" + String(repeating: "6", count: 64))],
        ],
        "variants": [
            [
                "platform": ["os": "linux", "architecture": "arm64"], "size": 10,
                "config": [
                    "config": ["Env": ["PGDATA=/var/lib/postgresql/data"], "Cmd": ["postgres"]],
                    "rootfs": ["type": "layers"],
                ],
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
        let folder = directory + "/data"
        let created = try await docker.run([
            "create", "-v", folder + ":/var/lib/postgresql/data:Z", "docker.io/library/supabaseish:1",
        ])
        #expect(created.code == 0, "\(String(decoding: created.stderr, as: UTF8.self))")
        #expect(store.snapshot().containers.values.first?.mounts.first?.filesystem == "ext4")
        #expect(FileManager.default.fileExists(atPath: folder + "/" + bindVolumeDiskName))
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_ENGINE"] == "1"))
func nativeDockAirComposeSharedVolumeSelection() async throws {
    try await verifySharedVolume(bind: false)
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_BIND_VOLUME"] == "1"))
func nativeDockAirComposeLocalBindVolume() async throws {
    try await verifySharedVolume(bind: true)
}

private func verifySharedVolume(bind: Bool) async throws {
    let runtime = try await NativeRuntime()
    let image = "redis:7.4.5-alpine"
    _ = try await runtime.image(image)
    let baseline = try await capturePhase2Profile(runtime)
    let project = "snapshot-" + String(newID().prefix(12))
    let directory = try temporaryDirectory()
    let file = URL(fileURLWithPath: directory + "/compose.yaml")
    let device = directory + "/source"
    let marker = URL(fileURLWithPath: device + "/host-marker")
    if bind {
        try privateDirectory(device)
        try Data(project.utf8).write(to: marker)
    }
    let options = bind ? "{driver: local, driver_opts: {type: none, o: bind, device: \"\(device)\"}}" : "{}"
    let config = """
        services:
          redis:
            image: \(image)
            pull_policy: never
            network_mode: none
            entrypoint: [redis-server]
            command: [--dir, /data, --save, ""]
            healthcheck:
              test: [CMD, redis-cli, ping]
              interval: 1s
            volumes: [snapshots:/data]
          backup:
            image: \(image)
            pull_policy: never
            network_mode: none
            entrypoint: [sleep]
            command: ["600"]
            volumes: [snapshots:/data:ro]
        volumes:
          snapshots: \(options)
        """
    try Data(config.utf8).write(to: file)
    let client = directory + "/client"
    try privateDirectory(client + "/cli-plugins")
    try FileManager.default.createSymbolicLink(
        atPath: client + "/cli-plugins/docker-compose", withDestinationPath: try executablePath("docker-compose"))
    let socket = directory + "/docker.sock"
    var env = ProcessInfo.processInfo.environment.filter {
        !["DOCKER_", "DOCKAIR_", "COMPOSE_"].contains(where: $0.key.hasPrefix)
    }
    env["DOCKER_CONFIG"] = client
    env["DOCKER_HOST"] = "unix://" + socket
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    let cli = ProcessRunner(binary: binary, environment: env)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: env)
    let compose = ["compose", "--socket", socket, "-p", project, "-f", file.path]
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(gateway: Gateway(store: store, runtime: runtime), socket: socket)
    let redis = project + "-redis-1"
    let backup = project + "-backup-1"
    let volume = project + "_snapshots"

    func cleanup() async throws {
        do {
            _ = try await cli.checked(compose + ["down", "--volumes"], timeout: .seconds(90))
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
        if bind { try #require(try Data(contentsOf: marker) == Data(project.utf8)) }
        try #require(try await capturePhase2Profile(runtime) == baseline, "retained fixture \(directory)")
        try FileManager.default.removeItem(atPath: directory)
    }

    do {
        // Starting only the data writer must still reserve a volume the backup service can attach.
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let stdinCompose = ["compose", "--socket", socket, "-p", project, "-f", "-"]
        _ = try await cli.checked(stdinCompose + ["up", "-d", "--wait", "redis"], timeout: .seconds(90), stdin: input)
        let writer = try store.container(redis).id
        try #require(store.snapshot().containers.count == 1)
        let reply = try await docker.checked(["exec", redis, "redis-cli", "--raw", "set", "project", project])
        try #require(reply == Data("OK\n".utf8))
        _ = try await docker.checked(["exec", redis, "redis-cli", "save"])
        _ = try await cli.checked(compose + ["up", "-d", "--wait", "backup"], timeout: .seconds(90))
        try #require(try store.container(redis).id == writer)
        let consumer = try store.container(backup).id
        let info = try #require(try JSON.decode(await docker.checked(["volume", "inspect", volume])).array.first)
        if bind {
            try #require(info["Options"]["type"] == "none" && info["Options"]["device"].string == device)
            try #require(try await docker.checked(["exec", backup, "cat", "/data/host-marker"]) == Data(project.utf8))
            try #require(FileManager.default.fileExists(atPath: device + "/dump.rdb"))
        } else {
            try #require(info["Options"]["type"] == "directory")
        }
        let check = try await docker.checked(["exec", backup, "redis-check-rdb", "/data/dump.rdb"])
        try #require(String(decoding: check, as: UTF8.self).contains("1 keys read"))
        let writerHash = try await docker.checked(["exec", redis, "sha256sum", "/data/dump.rdb"])
        try #require(try await docker.checked(["exec", backup, "sha256sum", "/data/dump.rdb"]) == writerHash)
        let denied = try await docker.run(["exec", backup, "touch", "/data/backup-write"])
        try #require(
            denied.code != 0 && String(decoding: denied.stderr, as: UTF8.self).lowercased().contains("read-only"))
        _ = try await cli.checked(compose + ["up", "-d", "--wait"], timeout: .seconds(90))
        try #require(try store.container(redis).id == writer && store.container(backup).id == consumer)
        if bind {
            let other = directory + "/other"
            try privateDirectory(other)
            try Data(config.replacingOccurrences(of: device, with: other).utf8).write(to: file, options: .atomic)
            let changed = try await cli.run(compose + ["up", "-d", "--wait"], timeout: .seconds(60))
            try #require(changed.code != 0 && String(decoding: changed.stderr, as: UTF8.self).contains("volume"))
            try #require(try store.container(redis).id == writer && store.container(backup).id == consumer)
            try #require(try FileManager.default.contentsOfDirectory(atPath: other).isEmpty)
            try Data(config.utf8).write(to: file, options: .atomic)
            _ = try await cli.checked(compose + ["down", "--volumes"], timeout: .seconds(90))
            try #require(store.snapshot().volumes[volume] == nil)
            try #require(try Data(contentsOf: URL(fileURLWithPath: device + "/dump.rdb")).count > 0)
        }
    } catch {
        do { try await cleanup() } catch { Issue.record("Shared volume cleanup failed: \(error)") }
        throw error
    }
    try await cleanup()
}

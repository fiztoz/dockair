import Darwin
import Foundation
import Testing

@testable import DockAirCore

@Test func socketAliasReleasesItsDirectoryLockWhenTheOperationReturns() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let first = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    try #require(first >= 0)
    defer { close(first) }
    let second = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    try #require(second >= 0)
    defer { close(second) }
    let parent = URL(fileURLWithPath: root, isDirectory: true)
    for install in [true, false] {
        _ = try configureAlias(
            first, parent: parent, target: root + "/gateway.sock", receipt: ".receipt", install: install)
        try #require(flock(second, LOCK_EX | LOCK_NB) == 0)
        #expect(flock(second, LOCK_UN) == 0)
    }
}

@Test func dockerSystemSocketAliasServesClientAndPreservesForeignEntries() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let directory = URL(fileURLWithPath: root + "/run", isDirectory: true)
    try privateDirectory(directory.path)
    let alias = directory.appendingPathComponent("docker.sock")
    let socket = root + "/gateway.sock"
    let gateway = Gateway(store: try Store(directory: root + "/state"), runtime: FixtureRuntime())
    let server = try await GatewayServer.start(gateway: gateway, socket: socket)
    func configure(_ install: Bool) async throws -> String {
        try await configureSystemAlias(socket: socket, parent: directory, gatewayOwner: geteuid(), install: install)
    }
    do {
        await #expect(throws: APIError.self) {
            try await configureSystemAlias(
                socket: socket, parent: directory, gatewayOwner: geteuid() ^ 1, install: true)
        }
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: socket)
        await #expect(throws: APIError.self) { try await configure(true) }
        await #expect(throws: APIError.self) { try await configure(false) }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: alias.path) == socket)
        try FileManager.default.removeItem(at: alias)
        #expect(try await configure(true) == alias.path)
        #expect(try await configure(true) == alias.path)
        #expect(try await requestDaemon(socket: alias.path, path: "/_ping").status == 200)
        if let binary = try? executablePath("docker") {
            let docker = ProcessRunner(binary: binary)
            let output = try await docker.checked([
                "--host", "unix://" + alias.path, "version", "--format", "{{.Server.APIVersion}}",
            ])
            #expect(
                String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    == dockerAPIVersion)
        }
        await server.stop()
        #expect(try await configure(false) == alias.path)
        #expect(try await configure(false) == alias.path)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    } catch {
        await server.stop()
        throw error
    }
}

@Test func dockerUserSocketAliasServesDockerAndRemovesAfterGatewayStops() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let home = URL(fileURLWithPath: root)
    let target = root + "/gateway.sock"
    let gateway = Gateway(store: try Store(directory: root + "/state"), runtime: FixtureRuntime())
    let server = try await GatewayServer.start(gateway: gateway, socket: target)
    do {
        let alias = try await configureDockerUserSocket(socket: target, home: home, install: true)
        #expect(alias == root + "/.docker/run/docker.sock")
        #expect(try await configureDockerUserSocket(socket: target, home: home, install: true) == alias)
        let result = try await requestDaemon(socket: alias, path: "/_ping")
        #expect(result.status == 200 && String(decoding: result.body, as: UTF8.self) == "OK")
        if let binary = try? executablePath("docker") {
            let docker = ProcessRunner(
                binary: binary, environment: ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
            )
            let api = try await docker.checked([
                "--host", "unix://" + alias, "version", "--format", "{{.Server.APIVersion}}",
            ])
            #expect(
                String(decoding: api, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == dockerAPIVersion
            )
        }
        await server.stop()
        #expect(try await configureDockerUserSocket(socket: target, home: home, install: false) == alias)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root + "/.docker/run").isEmpty)
        #expect(try await configureDockerUserSocket(socket: target, home: home, install: false) == alias)
    } catch {
        await server.stop()
        throw error
    }
}

@Test func dockerUserSocketRefusesOccupiedOrRedirectedPaths() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let home = URL(fileURLWithPath: root)
    let target = root + "/gateway.sock"
    let gateway = Gateway(store: try Store(directory: root + "/state"), runtime: FixtureRuntime())
    let server = try await GatewayServer.start(gateway: gateway, socket: target)
    let dir = root + "/.docker/run"
    let alias = dir + "/docker.sock"
    do {
        try privateDirectory(dir)
        // A manually-created link has the same target, but DockAir did not install it.
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: target)
        for install in [true, false] {
            await #expect(throws: APIError.self) {
                try await configureDockerUserSocket(socket: target, home: home, install: install)
            }
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: alias) == target)
        }
        try FileManager.default.removeItem(atPath: alias)
        _ = try await configureDockerUserSocket(socket: target, home: home, install: true)
        try FileManager.default.removeItem(atPath: alias)
        try Data("foreign".utf8).write(to: URL(fileURLWithPath: alias))
        await #expect(throws: APIError.self) {
            try await configureDockerUserSocket(socket: target, home: home, install: false)
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: alias)) == Data("foreign".utf8))
        try FileManager.default.moveItem(atPath: dir, toPath: root + "/foreign-run")
        try FileManager.default.createSymbolicLink(atPath: dir, withDestinationPath: root + "/foreign-run")
        await #expect(throws: POSIXError.self) {
            try await configureDockerUserSocket(socket: target, home: home, install: true)
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: alias)) == Data("foreign".utf8))
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

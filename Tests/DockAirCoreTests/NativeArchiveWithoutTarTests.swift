import Foundation
import Testing

@testable import DockAirCore

/// UBI-minimal has `sh`, `stat`, `cat`, `mkdir`, `chmod` and `touch`, but no `find` or `tar`.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeDockerArchiveUploadWithoutTar() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let name = "dockair-notar-" + newID().prefix(10)
    @Sendable func call(_ arguments: [String], code: Int32 = 0) async throws -> String {
        let result = try await docker.run(arguments, timeout: .seconds(180))
        guard result.code == code else {
            throw APIError(
                500,
                "docker \(arguments.joined(separator: " ")): \(result.code), \(String(decoding: result.stdout + result.stderr, as: UTF8.self))"
            )
        }
        return String(decoding: result.stdout + result.stderr, as: UTF8.self)
    }
    @Sendable func cleanup() async {
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
    }
    do {
        _ = try await call([
            "run", "-d", "--name", String(name), "--network", "none", "--memory", "256m", "--cpus", "1",
            "registry.access.redhat.com/ubi9/ubi-minimal:9.6", "sleep", "300",
        ])
        #expect(try await call(["exec", String(name), "sh", "-c", "command -v tar || echo none"]) == "none\n")
        let source = directory + "/source"
        try privateDirectory(source + "/nested")
        let filename = "quote' $(touch injected);.bin"
        try Data("payload".utf8).write(to: URL(fileURLWithPath: source + "/" + filename))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o751, .modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
            ofItemAtPath: source + "/" + filename)
        try Data("nested-data".utf8).write(to: URL(fileURLWithPath: source + "/nested/value"))
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: source + "/nested/value")

        _ = try await call(["cp", source + "/" + filename, "\(name):/tmp/renamed"])
        #expect(try await call(["exec", String(name), "cat", "/tmp/renamed"]) == "payload")
        #expect(
            try await call(["exec", String(name), "stat", "-c", "%a %u:%g %Y", "/tmp/renamed"])
                == "751 0:0 1700000000\n")
        _ = try await call(["cp", source, "\(name):/srv/tree"])
        #expect(try await call(["exec", String(name), "cat", "/srv/tree/nested/value"]) == "nested-data")
        #expect(try await call(["exec", String(name), "stat", "-c", "%a", "/srv/tree/nested/value"]) == "640\n")
        // The name travels as an argument, never as shell source.
        _ = try await call([
            "exec", String(name), "sh", "-c",
            "! ls /injected /tmp/injected /srv/injected /srv/tree/injected 2>/dev/null",
        ])

        // Downloads still need find and tar.
        let download = try await call(["cp", "\(name):/tmp/renamed", directory + "/downloaded"], code: 1)
        #expect(download.contains("find and tar"), "\(download)")
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}

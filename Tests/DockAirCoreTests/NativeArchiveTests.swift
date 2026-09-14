import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeDockerArchiveCopy() async throws {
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
    let name = "dockair-archive-" + newID().prefix(10)
    @Sendable func call(_ arguments: [String], code: Int32 = 0) async throws -> String {
        FileHandle.standardError.write(Data("Checking docker \(arguments.joined(separator: " "))\n".utf8))
        let result = try await docker.run(arguments, timeout: .seconds(120))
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
            "--user", "1000:1000", "--workdir", "/tmp", "alpine:3.22", "sleep", "300",
        ])
        let source = directory + "/source"
        try privateDirectory(source)
        let payload = Data((0..<(2 << 20)).map { UInt8($0 % 251) })
        let filename = "quote' $(touch injected);.bin"
        try payload.write(to: URL(fileURLWithPath: source + "/" + filename))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o751, .modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
            ofItemAtPath: source + "/" + filename)
        _ = try await call(["cp", source + "/" + filename, "\(name):/tmp/renamed"])
        _ = try await call(["cp", "\(name):/tmp/renamed", directory + "/downloaded"])
        #expect(try Data(contentsOf: URL(fileURLWithPath: directory + "/downloaded")) == payload)
        #expect(
            try await call(["exec", String(name), "stat", "-c", "%a %Y", "/tmp/renamed"]).trimmingCharacters(
                in: .whitespacesAndNewlines) == "751 1700000000")
        #expect(
            try await call(["exec", String(name), "stat", "-c", "%a", "/tmp"]).trimmingCharacters(
                in: .whitespacesAndNewlines) == "1777")

        try privateDirectory(source + "/nested")
        try Data("nested-data".utf8).write(to: URL(fileURLWithPath: source + "/nested/value"))
        _ = try await call(["cp", source, "\(name):/tmp/tree"])
        let typeConflict = await gateway.handle(
            try Request(
                method: "PUT", uri: "/containers/\(name)/archive?path=/tmp&noOverwriteDirNonDir=true",
                body: tarEntry(name: "tree", content: "must-not-replace-directory")))
        #expect(typeConflict.status == 409)
        _ = try await call(["cp", "\(name):/tmp/tree", directory + "/tree-copy"])
        #expect(try String(contentsOfFile: directory + "/tree-copy/nested/value", encoding: .utf8) == "nested-data")
        #expect(try Data(contentsOf: URL(fileURLWithPath: directory + "/tree-copy/" + filename)) == payload)
        _ = try await call(["cp", "\(name):/tmp/tree/.", directory + "/contents-copy"])
        #expect(try String(contentsOfFile: directory + "/contents-copy/nested/value", encoding: .utf8) == "nested-data")
        _ = try await call(["cp", source + "/nested/.", "\(name):/tmp"])
        #expect(try await call(["exec", String(name), "cat", "/tmp/value"]) == "nested-data")
        _ = try await call(["exec", String(name), "test", "!", "-e", "/tmp/injected"])
        _ = try await call(["cp", "\(name):/no-such-file", directory + "/absent"], code: 1)
        _ = try await call(["cp", source, "\(name):/tmp/renamed"], code: 1)
        _ = try await call(["exec", "--user", "0", String(name), "ln", "-s", "/tmp/renamed", "/tmp/link"])
        _ = try await call(["cp", "\(name):/tmp/link", directory + "/link"], code: 1)
        _ = try await call(["cp", source + "/" + filename, "\(name):/tmp/link"], code: 1)
        let linkedParent = await gateway.handle(
            try Request(
                method: "PUT", uri: "/containers/\(name)/archive?path=/tmp",
                body: tarEntry(name: "link/child", content: "must-not-follow-link")))
        #expect(linkedParent.status == 501)
        _ = try await call(["stop", "--time", "1", String(name)])
        _ = try await call(["cp", "\(name):/tmp/renamed", directory + "/stopped"])
        #expect(try Data(contentsOf: URL(fileURLWithPath: directory + "/stopped")) == payload)
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: store.directory).allSatisfy {
                !$0.hasPrefix("archive-")
            })
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}

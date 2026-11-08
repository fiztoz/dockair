import Foundation
import Testing

@testable import DockAirCore

/// Reports and prunes only the cache records of one uniquely tokened build, so
/// the shared builder's other cache is left alone.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILD"] == "1"))
func nativeDockerBuildCachePrune() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_BUILDKIT"] = "0"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let token = "dockair-cache-" + newID().prefix(12)
    let tag = token + ":latest"
    let context = directory + "/context"
    try privateDirectory(context)
    try Data("FROM alpine:3.22\nRUN echo \(token) > /proof\n".utf8)
        .write(to: URL(fileURLWithPath: context + "/Dockerfile"))
    func records() async throws -> [JSON] {
        let response = await gateway.handle(try Request(method: "GET", uri: "/v1.45/system/df?type=build-cache"))
        try #require(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
        return try JSON.decode(response.body)["BuildCache"].array.filter {
            $0["Description"].string.contains(token)
        }
    }
    func prune(_ id: String) async throws -> JSON {
        let filters = try #require(
            String(decoding: JSON.object(["id": [.string(id)]]).data(), as: UTF8.self)
                .addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        let response = await gateway.handle(try Request(method: "POST", uri: "/v1.45/build/prune?filters=" + filters))
        try #require(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
        return try JSON.decode(response.body)
    }
    func cleanup() async {
        for record in (try? await records()) ?? [] { _ = try? await prune(record["ID"].string) }
        _ = try? await docker.run(["rmi", tag], timeout: .seconds(60))
        await server.stop()
    }
    do {
        let built = try await docker.run(["build", "-q", "-t", tag, context], timeout: .seconds(300))
        try #require(built.code == 0, "\(String(decoding: built.stderr, as: UTF8.self))")
        let created = try await records()
        try #require(!created.isEmpty, "the build left no cache record naming its token")
        for record in created {
            #expect(record["Type"] == "regular" && record["Size"].int > 0 && record["InUse"] == false)
            let report = try await prune(record["ID"].string)
            #expect(report["CachesDeleted"] == [record["ID"]], "\(report)")
            #expect(report["SpaceReclaimed"].int == record["Size"].int)
        }
        #expect(try await records().isEmpty)
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}

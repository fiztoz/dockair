import Foundation
import Testing

@testable import DockAirCore

/// Explicitly selected cached image only: no pulls, loads or native VMs.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_HISTORY_IMAGE"] != nil))
func nativeDockerImageHistory() async throws {
    let reference = try #require(ProcessInfo.processInfo.environment["DOCKAIR_TEST_HISTORY_IMAGE"])
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let image = try await runtime.image(reference)
    let variant = try #require(imageVariant(image))
    let history = variant["config"]["history"].array
    #expect(!history.isEmpty, "select a cached arm64 image with recorded history")
    let id = image["configuration"]["descriptor"]["digest"].string
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    environment["DOCKER_HOST"] = "unix://" + server.socket
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    do {
        let raw = await gateway.handle(try Request(method: "GET", uri: "/images/" + id + "/history"))
        #expect(raw.status == 200)
        let rawRows = try JSON.decode(raw.body).array
        let commands = history.reversed().map { $0["created_by"].string }
        #expect(rawRows.map { $0["CreatedBy"].string } == commands)
        for selector in [reference, id] {
            let result = try await docker.run([
                "image", "history", "--no-trunc", "--human=false", "--format", "{{json .}}", selector,
            ])
            #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
            let rows = try String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map {
                try JSON.decode(Data($0.utf8))
            }
            #expect(rows.count == history.count)
            #expect(rows.first?["ID"].string == id)
            #expect(rows.dropFirst().allSatisfy { $0["ID"] == "<missing>" })
            // Docker's formatter replaces tabs even with --no-trunc; the raw
            // API assertion above independently checks lossless OCI text.
            #expect(
                rows.map { $0["CreatedBy"].string } == commands.map { $0.replacingOccurrences(of: "\t", with: " ") })
            #expect(rows.map { $0["Comment"].string } == history.reversed().map { $0["comment"].string })
            let sizes = rows.compactMap { Int64($0["Size"].string) }
            #expect(sizes.count == rows.count)
            let nonempty = history.filter { !$0["empty_layer"].bool }.count
            #expect(sizes.reduce(0, +) == variant["layers"].array.prefix(nonempty).reduce(0) { $0 + $1["size"].int })
        }
        let absent = try await docker.run(["history", "dockair-history-missing-" + newID().prefix(12) + ":latest"])
        #expect(absent.code != 0)
        #expect(!absent.stderr.isEmpty)
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

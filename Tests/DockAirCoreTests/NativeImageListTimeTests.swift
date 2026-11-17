import Foundation
import Testing

@testable import DockAirCore

/// Cached catalog and Docker CLI only: no pulls, new images, tags, containers or service changes.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_IMAGE_LIST"] == "1"))
func nativeImageListCreationTimeFilters() async throws {
    let runtime = try await NativeRuntime()
    let before = try await runtime.images()
    let groups = try imageIdentityGroups(before)
    var times: [String: PruneTimestamp] = [:]
    // Independent expected-set construction from original OCI strings, not the production window.
    for (id, images) in groups {
        if let date = images.first?["variants"].array.compactMap({
            imageCreationTimestamp($0["config"]["created"].string)
        }).min() {
            times[id] = date
        }
    }
    let ordered = times.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value < $1.value }
    try #require(
        ordered.count >= 2 && ordered.first?.value != ordered.last?.value,
        "requires cached images with distinct creation dates")
    let nonnegative = ordered.filter { $0.value.seconds >= 0 }
    try #require(!nonnegative.isEmpty, "requires a cached nonnegative creation date for bounded until syntax")
    let anchor = nonnegative[nonnegative.count / 2]
    let expectedBefore = Set(times.filter { $0.value < anchor.value }.keys)
    let expectedSince = Set(times.filter { $0.value > anchor.value }.keys)
    let until = "\(anchor.value.seconds)." + String(format: "%09d", anchor.value.nanoseconds)
    func inventory(_ images: [JSON]) -> [String] {
        images.map { imageStoreReference($0) + "|" + $0["configuration"]["descriptor"]["digest"].string }.sorted()
    }
    let nativeContainers = try await runtime.containers()
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = try ProcessRunner(binary: executablePath("docker"), environment: environment)
    do {
        var cases = [
            (["before=" + anchor.key], expectedBefore),
            (["since=" + String(anchor.key.dropFirst(7).prefix(12))], expectedSince),
            (["until=" + until], expectedBefore),
        ]
        if let named = groups[anchor.key]?.first(where: { !isInternalImageName(imageStoreReference($0)) }) {
            cases.append((["before=" + imageStoreReference(named)], expectedBefore))
        }
        for (filters, expected) in cases {
            let result = try await docker.run(
                ["images", "--quiet", "--no-trunc"] + filters.flatMap { ["--filter", $0] }, timeout: .seconds(30))
            try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
            #expect(
                Set(String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map(String.init)) == expected)
        }
        #expect(
            inventory(try await runtime.images()) == inventory(before), "read-only filters changed image references")
        let afterContainers = try await runtime.containers()
        #expect(
            afterContainers.sorted { $0["id"].string < $1["id"].string }
                == nativeContainers.sorted { $0["id"].string < $1["id"].string })
        print(
            "native image time filters: \(groups.count) image IDs, \(cases.count) CLI cases; image/container inventories unchanged"
        )
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

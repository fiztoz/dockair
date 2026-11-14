import Foundation
import Testing

@testable import DockAirCore

/// Uses existing aliases only: no native fixtures, reconciliation, server or mutations.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_IMAGE_IDENTITY"] == "1"))
func nativeImageIdentityMatchesExistingCatalog() async throws {
    let runtime = try await NativeRuntime()
    let before = try await runtime.images()
    // Independent grouping keeps this acceptance check from sharing the production helper.
    let groups = Dictionary(grouping: before) { $0["configuration"]["descriptor"]["digest"].string }
    try #require(!groups.keys.contains(""))
    let selectedID = try #require(
        groups.keys.sorted().first { id in
            let aliases = groups[id] ?? []
            return aliases.count > 1 && aliases.allSatisfy { imageVariant($0) != nil }
        }, "read-only image identity acceptance needs an existing multi-reference arm64 image")
    let aliases = try #require(groups[selectedID])
    let native = try #require(aliases.min { imageStoreReference($0) < imageStoreReference($1) })
    let reference = imageStoreReference(native)
    let split = aliases.map { imageRepoReferences($0["configuration"]["name"].string) }
    let expectedTags = Set(split.flatMap { $0.tags.strings }).sorted()
    let expectedDigests = Set(split.flatMap { $0.digests.strings }).sorted()
    func identities(_ images: [JSON]) -> [String] {
        images.map { imageStoreReference($0) + "\t" + $0["configuration"]["descriptor"]["digest"].string }.sorted()
    }
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    do {
        let infoResponse = await gateway.handle(try Request(method: "GET", uri: "/v1.45/info"))
        try #require(infoResponse.status == 200)
        let info = try JSON.decode(infoResponse.body)
        #expect(info["Images"].int == Int64(groups.count))
        let listResponse = await gateway.handle(try Request(method: "GET", uri: "/v1.45/images/json"))
        try #require(listResponse.status == 200)
        let listed = try JSON.decode(listResponse.body).array
        #expect(listed.count == groups.count)
        let listedIDsMatch = Set(listed.map { $0["Id"].string }) == Set(groups.keys)
        #expect(listedIDsMatch)
        for lookup in [reference, selectedID] {
            let start = ContinuousClock.now
            let response = await gateway.handle(try Request(method: "GET", uri: "/v1.45/images/\(lookup)/json"))
            let elapsed = start.duration(to: .now)
            try #require(response.status == 200)
            let inspected = try JSON.decode(response.body)
            // Assert booleans so a failure cannot dump native configuration/environment values.
            let correctID = inspected["Id"].string == selectedID
            let tagsMatch = inspected["RepoTags"].strings == expectedTags
            let digestsMatch = inspected["RepoDigests"].strings == expectedDigests
            #expect(correctID)
            #expect(tagsMatch)
            #expect(digestsMatch)
            print("native image inspect \(lookup == selectedID ? "ID" : "reference"): \(elapsed)")
        }
        let unchanged = identities(try await runtime.images()) == identities(before)
        #expect(unchanged, "native reference/ID inventory changed during the read-only check")
        print(
            "native image identity: \(before.count) references, \(groups.count) IDs, \(aliases.count) selected aliases")
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

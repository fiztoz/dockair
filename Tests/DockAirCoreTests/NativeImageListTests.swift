import Foundation
import Testing

@testable import DockAirCore

/// Read-only native acceptance: no image fixtures are created or removed.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_IMAGE_LIST"] == "1"))
func nativeImageListGroupsExistingReferences() async throws {
    let runtime = try await NativeRuntime()
    let before = try await runtime.images()
    try #require(!before.isEmpty, "native image-list acceptance needs an existing image catalog")
    let groups = Dictionary(grouping: before) { $0["configuration"]["descriptor"]["digest"].string }
    try #require(!groups.keys.contains(""))
    func identities(_ images: [JSON]) -> [String] {
        images.map { imageStoreReference($0) + "\t" + $0["configuration"]["descriptor"]["digest"].string }.sorted()
    }
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    // Deliberately do not reconcile/start a server: only the list route runs.
    do {
        let response = await gateway.handle(try Request(method: "GET", uri: "/v1.45/images/json"))
        try #require(response.status == 200)
        let summaries = try JSON.decode(response.body).array
        #expect(summaries.count == groups.count)
        let idsMatch = Set(summaries.map { $0["Id"].string }) == Set(groups.keys)
        #expect(idsMatch)
        for summary in summaries {
            let aliases = try #require(groups[summary["Id"].string])
            let references = aliases.map { imageRepoReferences($0["configuration"]["name"].string) }
            let tagsMatch = summary["RepoTags"].strings == Set(references.flatMap { $0.tags.strings }).sorted()
            let digestsMatch = summary["RepoDigests"].strings == Set(references.flatMap { $0.digests.strings }).sorted()
            #expect(tagsMatch)
            #expect(digestsMatch)
        }
        let unchanged = identities(try await runtime.images()) == identities(before)
        #expect(unchanged, "native image reference/ID inventory changed during the read-only check")
        print(
            "native image list: \(before.count) references, \(groups.count) image IDs, \(groups.values.filter { $0.count > 1 }.count) multi-reference IDs"
        )
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

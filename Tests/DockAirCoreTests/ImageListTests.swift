import Foundation
import Testing

@testable import DockAirCore

extension FixtureRuntime {
    func setImageListSnapshots(_ images: [JSON]) { listedImages = images }
}

private func imageListSnapshot(_ name: String, id: String) -> JSON {
    [
        "configuration": [
            "name": .string(name), "creationDate": "2026-09-08T00:00:00Z",
            "descriptor": ["digest": .string(id)],
        ],
        "variants": [
            [
                "platform": ["os": "linux", "architecture": "arm64"], "size": 1024,
                "config": ["config": [:], "rootfs": ["type": "layers", "diff_ids": []]],
            ]
        ],
    ]
}

private func withImageListSnapshots(
    _ images: [JSON], _ body: (Gateway) async throws -> Void
) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    await runtime.setImageListSnapshots(images)
    let gateway = Gateway(store: store, runtime: runtime)
    await gateway.reconcile()
    do {
        try await body(gateway)
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

private func imageList(_ gateway: Gateway, query: String = "") async throws -> [JSON] {
    let fixture = await gateway.runtime as? FixtureRuntime
    let runtime = try #require(fixture)
    let before = await runtime.imagesCallCount
    let response = await gateway.handle(try Request(method: "GET", uri: "/images/json" + query))
    #expect(await runtime.imagesCallCount == before + 1)
    #expect(await runtime.imageLookups.isEmpty)
    #expect(await runtime.diskUsageCalls == 0)
    try #require(response.status == 200)
    return try JSON.decode(response.body).array
}

private let imageListID = "sha256:" + String(repeating: "a", count: 64)
private let imageListDigest = "sha256:" + String(repeating: "b", count: 64)
private let imageListTag1 = "docker.io/library/alpine:one"
private let imageListTag2 = "docker.io/library/alpine:two"
private let imageListAlias = "docker.io/library/alpine@" + imageListDigest
// Docker reports familiar names.
private let imageListName1 = "alpine:one"
private let imageListName2 = "alpine:two"
private let imageListPinned = "alpine@" + imageListDigest

private var sharedImageSnapshots: [JSON] {
    [imageListTag1, imageListTag2, imageListAlias].map { imageListSnapshot($0, id: imageListID) }
}

@Test func imageListCombinesReferencesForSameDescriptor() async throws {
    try await withImageListSnapshots(sharedImageSnapshots) { gateway in
        let images = try await imageList(gateway)
        let image = try #require(images.count == 1 ? images.first : nil)
        #expect(image["Id"].string == imageListID)
        #expect(image["RepoTags"].array.map(\.string) == [imageListName1, imageListName2])
        #expect(image["RepoDigests"].array.map(\.string) == [imageListPinned])
    }
}

@Test func imageListDanglingFilterDoesNotSelectTaggedDescriptorViaAlias() async throws {
    try await withImageListSnapshots(sharedImageSnapshots) { gateway in
        let filterJSON: JSON = ["dangling": ["true"]]
        let filters = String(decoding: try filterJSON.data(), as: UTF8.self)
        let encoded = try #require(filters.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        let images = try await imageList(gateway, query: "?filters=" + encoded)
        #expect(!images.contains { $0["Id"].string == imageListID })
    }
}

private func imageListQuery(_ filters: JSON) throws -> String {
    let value = String(decoding: try filters.data(), as: UTF8.self)
    return "?filters=" + (try #require(value.addingPercentEncoding(withAllowedCharacters: .alphanumerics)))
}

@Test func imageListDeduplicatesAndIsPermutationInvariant() async throws {
    let snapshots = sharedImageSnapshots + [sharedImageSnapshots[0], sharedImageSnapshots[2]]
    var first: [JSON] = []
    try await withImageListSnapshots(snapshots) { gateway in first = try await imageList(gateway) }
    try await withImageListSnapshots(snapshots.reversed().map { $0 }) { gateway in
        let second = try await imageList(gateway)
        let image = try #require(second.count == 1 ? second.first : nil)
        let original = try #require(first.count == 1 ? first.first : nil)
        #expect(image["RepoTags"].array.map(\.string) == [imageListName1, imageListName2])
        #expect(image["RepoDigests"].array.map(\.string) == [imageListPinned])
        #expect(image == original)
    }
}

@Test func imageListReferenceProjectionPrecedesDangling() async throws {
    try await withImageListSnapshots(sharedImageSnapshots) { gateway in
        let query = try imageListQuery(["reference": [.string(imageListAlias)], "dangling": ["true"]])
        let images = try await imageList(gateway, query: query)
        let image = try #require(images.count == 1 ? images.first : nil)
        #expect(image["RepoTags"].array.isEmpty)
        #expect(image["RepoDigests"].array.map(\.string) == [imageListPinned])
        let named = try await imageList(
            gateway, query: imageListQuery(["reference": [.string(imageListAlias)], "dangling": ["false"]]))
        #expect(named.count == 1)
    }
}

@Test func imageListInactiveAndEquivalentDanglingFilters() async throws {
    try await withImageListSnapshots(sharedImageSnapshots) { gateway in
        let baseline = try await imageList(gateway)
        let inactive = try await imageList(gateway, query: imageListQuery(["reference": [], "dangling": []]))
        #expect(inactive == baseline)
        let inactiveSet = try await imageList(
            gateway, query: imageListQuery(["dangling": ["true": false, "false": false]]))
        #expect(inactiveSet == baseline)
        let duplicate = try await imageList(gateway, query: imageListQuery(["dangling": ["false", "0"]]))
        #expect(duplicate == baseline)
        let trueOnly = try await imageList(gateway, query: imageListQuery(["dangling": ["true"]]))
        let equivalent = try await imageList(gateway, query: imageListQuery(["dangling": ["true", "1"]]))
        #expect(equivalent == trueOnly)
    }
}

@Test func imageListRejectsMissingAndEmptyNativeIDs() async throws {
    var missingID = imageListSnapshot(imageListTag1, id: imageListID)
    missingID["configuration"]["descriptor"] = [:]
    let emptyID = imageListSnapshot(imageListTag1, id: "")
    var numericID = imageListSnapshot(imageListTag1, id: imageListID)
    numericID["configuration"]["descriptor"]["digest"] = 123
    for snapshot in [missingID, emptyID, numericID] {
        try await withImageListSnapshots([snapshot]) { gateway in
            let response = await gateway.handle(try Request(method: "GET", uri: "/images/json"))
            #expect(response.status == 502)
        }
    }
}

@Test func imageListRejectsInvalidFiltersBeforeRuntimeSnapshot() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    let cases: [(String, Int)] = [
        ("?filters=%7B", 400),
        (try imageListQuery(["dangling": ["yes"]]), 400),
        (try imageListQuery(["dangling": [""]]), 400),
        (try imageListQuery(["dangling": ["true", "yes"]]), 400),
        (try imageListQuery([]), 400),
        (try imageListQuery(["reference": "value"]), 400),
        (try imageListQuery(["reference": [1]]), 400),
        (try imageListQuery(["reference": ["x": "true"]]), 400),
        (try imageListQuery(["dangling": ["true", "false"]]), 400),
        (try imageListQuery(["not-supported": ["x"]]), 501),
    ]
    for (query, status) in cases {
        let before = await runtime.imagesCallCount
        let response = await gateway.handle(try Request(method: "GET", uri: "/images/json" + query))
        #expect(response.status == status)
        #expect(await runtime.imagesCallCount == before)
        #expect(await runtime.imageLookups.isEmpty)
        #expect(await runtime.diskUsageCalls == 0)
    }
    let before = await runtime.imagesCallCount
    let response = await gateway.handle(try Request(method: "GET", uri: "/images/json"))
    #expect(response.status == 200)
    #expect(await runtime.imagesCallCount == before + 1)
    #expect(await runtime.diskUsageCalls == 0)
    await gateway.closeStreams()
}

@Test func imageListMixedDigestAndUnnamedGroups() async throws {
    let digestID = "sha256:" + String(repeating: "c", count: 64)
    let unnamedID = "sha256:" + String(repeating: "d", count: 64)
    let digestName = "docker.io/library/busybox@" + imageListDigest
    let snapshots =
        sharedImageSnapshots + [
            imageListSnapshot(digestName, id: digestID), imageListSnapshot(unnamedID, id: unnamedID),
        ]
    try await withImageListSnapshots(snapshots) { gateway in
        func ids(_ images: [JSON]) -> Set<String> { Set(images.map { $0["Id"].string }) }
        let all = try await imageList(gateway)
        let dangling = try await imageList(gateway, query: imageListQuery(["dangling": ["true"]]))
        let named = try await imageList(gateway, query: imageListQuery(["dangling": ["false"]]))
        let referenced = try await imageList(gateway, query: imageListQuery(["reference": ["*"]]))
        #expect(ids(all) == Set([imageListID, digestID, unnamedID]))
        #expect(ids(dangling) == Set([digestID, unnamedID]))
        #expect(ids(named) == Set([imageListID, digestID]))
        #expect(ids(referenced) == Set([imageListID, digestID]))
    }
}

@Test func imageListMatchesFamiliarTagsAndRepositoriesWithoutSelectingOtherRegistries() {
    let hub = "docker.io/library/build-test-platform:test"
    let other = "registry.example/build-test-platform:test"
    let rows = [imageListSnapshot(hub, id: imageListID), imageListSnapshot(other, id: imageListID)]
    for pattern in ["build-test-platform:test", "build-test-platform", "build-test-platform:t*", hub] {
        #expect(imageGroupReferences(rows, matching: [pattern]).tags == ["build-test-platform:test"])
    }
    #expect(imageGroupReferences(rows, matching: [other]).tags == [other])
}

@Test func imageListReferenceOrLabelAndProjectsReferences() async throws {
    let otherID = "sha256:" + String(repeating: "c", count: 64)
    func labeled(_ name: String, _ id: String, _ tier: String) -> JSON {
        var image = imageListSnapshot(name, id: id)
        image["variants"] = [
            [
                "platform": ["os": "linux", "architecture": "arm64"], "size": 1024,
                "config": [
                    "config": ["Labels": ["team": "core", "tier": .string(tier)]],
                    "rootfs": ["type": "layers", "diff_ids": []],
                ],
            ]
        ]
        return image
    }
    let snapshots = [
        labeled(imageListTag1, imageListID, "prod"), labeled(imageListTag2, imageListID, "prod"),
        labeled("docker.io/library/busybox:one", otherID, "dev"),
    ]
    try await withImageListSnapshots(snapshots) { gateway in
        let filters: JSON = ["reference": ["*:one", .string(imageListTag2)], "label": ["team=core", "tier=prod"]]
        let images = try await imageList(gateway, query: imageListQuery(filters))
        let image = try #require(images.count == 1 ? images.first : nil)
        #expect(image["Id"].string == imageListID)
        #expect(image["RepoTags"].array.map(\.string) == [imageListName1, imageListName2])
        let projected = try await imageList(
            gateway,
            query: imageListQuery([
                "reference": [.string(imageListTag2), "does-not-match"], "label": ["team=core", "tier=prod"],
            ]))
        #expect(projected.count == 1)
        #expect(projected.first?["RepoTags"].array.map(\.string) == [imageListName2])
        #expect(projected.first?["RepoDigests"].array.isEmpty == true)
        #expect(
            try await imageList(gateway, query: imageListQuery(["reference": ["no-match*"], "label": ["team=core"]]))
                .isEmpty)
    }
}

@Test func imageListCreatedDescendingAndIDTieStable() async throws {
    let idB = "sha256:" + String(repeating: "b", count: 64)
    let idC = "sha256:" + String(repeating: "c", count: 64)
    var newest = imageListSnapshot("new:one", id: idC)
    newest["configuration"]["creationDate"] = "2026-09-09T00:00:00Z"
    let snapshots = [imageListSnapshot("old:two", id: idB), newest, imageListSnapshot("old:one", id: imageListID)]
    var first: [JSON] = []
    try await withImageListSnapshots(snapshots) { first = try await imageList($0) }
    try await withImageListSnapshots(Array(snapshots.reversed())) { gateway in
        let second = try await imageList(gateway)
        #expect(second.map { $0["Id"].string } == [idC, imageListID, idB])
        #expect(second == first)
    }
}

@Test func imageListRepresentativeUsesBuildReferenceBeforeProjection() async throws {
    var representative = imageListSnapshot(imageListTag2, id: imageListID)
    representative["buildReference"] = "a-store-key"
    representative["configuration"]["creationDate"] = "2026-09-09T00:00:00Z"
    var alias = imageListSnapshot(imageListTag1, id: imageListID)
    alias["buildReference"] = "z-store-key"
    var first: [JSON] = []
    let query = try imageListQuery(["reference": [.string(imageListTag1)]])
    try await withImageListSnapshots([representative, alias]) { gateway in
        let all = try await imageList(gateway)
        first = try await imageList(gateway, query: query)
        let unprojected = try #require(all.first)
        let projected = try #require(first.first)
        #expect(projected["Created"] == unprojected["Created"])
        #expect(projected["Created"].int == 1_788_912_000)
        #expect(projected["RepoTags"].array.map(\.string) == [imageListName1])
    }
    try await withImageListSnapshots([alias, representative]) { gateway in
        let second = try await imageList(gateway, query: query)
        #expect(second == first)
    }
}

@Test func imageListKeepsDistinctDescriptorsSeparate() async throws {
    let otherID = "sha256:" + String(repeating: "c", count: 64)
    try await withImageListSnapshots([
        imageListSnapshot(imageListTag1, id: imageListID),
        imageListSnapshot(imageListTag2, id: otherID),
    ]) { gateway in
        let images = try await imageList(gateway)
        #expect(images.count == 2)
        #expect(Set(images.map { $0["Id"].string }) == Set([imageListID, otherID]))
    }
}

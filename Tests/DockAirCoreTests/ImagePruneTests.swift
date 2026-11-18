import Foundation
import Testing

@testable import DockAirCore

private func storeImage(
    _ name: String, digest: String, created: String? = "2001-01-01T00:00:00Z", labels: JSON = [:]
) -> JSON {
    var config: JSON = ["config": ["Labels": labels], "rootfs": ["type": "layers", "diff_ids": []]]
    if let created { config["created"] = .string(created) }
    return [
        "configuration": [
            "name": .string(name), "creationDate": "2026-09-08T00:00:00Z", "descriptor": ["digest": .string(digest)],
        ],
        "variants": [["platform": ["os": "linux", "architecture": "arm64"], "size": 10, "config": config]],
    ]
}

private struct ImagePruneFixture: Sendable {
    let store: Store
    let runtime: FixtureRuntime
    let gateway: Gateway

    func add(_ images: JSON...) async { for image in images { await runtime.addImage(image) } }

    /// A native container from Apple's CLI that DockAir does not manage.
    func nativeUser(_ name: String, reference: String = "", digest: String = "") async {
        await runtime.replaceSnapshot(
            name,
            with: [
                "id": .string(name), "status": ["state": "stopped", "networks": []],
                "configuration": [
                    "labels": [:],
                    "image": ["reference": .string(reference), "descriptor": ["digest": .string(digest)]],
                ],
            ])
    }

    func prune(_ filters: JSON? = nil, prefix: String = "", extra: String = "", body: Data = Data()) async throws
        -> Response
    {
        var query = ""
        if let filters {
            let text = String(decoding: try filters.data(), as: UTF8.self)
            query = "?filters=" + (try #require(text.addingPercentEncoding(withAllowedCharacters: .alphanumerics)))
        }
        return await gateway.handle(
            try Request(method: "POST", uri: prefix + "/images/prune" + query + extra, body: body))
    }

    var names: Set<String> { get async { Set(await runtime.listedImages.map(imageStoreReference)) } }
}

private func withImagePruneFixture(_ body: (ImagePruneFixture) async throws -> Void) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    await gateway.reconcile()
    do {
        try await body(ImagePruneFixture(store: store, runtime: runtime, gateway: gateway))
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

private func imagesDeleted(_ response: Response) throws -> (entries: [JSON], reclaimed: Int64) {
    try #require(response.status == 200)
    let json = try JSON.decode(response.body)
    try #require(Set(json.object.keys) == Set(["ImagesDeleted", "SpaceReclaimed"]))
    return (json["ImagesDeleted"].array, json["SpaceReclaimed"].int)
}

private let danglingDigest = "sha256:" + String(repeating: "d", count: 64)
private let pinnedDigest = "sha256:" + String(repeating: "e", count: 64)

extension Gateway {
    fileprivate func imagePruneEvents() -> (String, AsyncStream<JSON>) {
        let id = newID()
        let (stream, continuation) = AsyncStream<JSON>.makeStream(bufferingPolicy: .bufferingOldest(32))
        subscribers[id] = EventSubscriber(include: { _ in true }, continuation: continuation)
        return (id, stream)
    }

    fileprivate func finishImagePruneEvents(_ id: String) { subscribers.removeValue(forKey: id)?.continuation.finish() }
}

@Test(arguments: ["", "/v1.41", "/v1.45"])
func imagePruneDefaultsToUnusedDanglingImages(prefix: String) async throws {
    try await withImagePruneFixture { (f) async throws in
        await f.add(
            storeImage(danglingDigest, digest: danglingDigest),
            storeImage("docker.io/library/redis@" + pinnedDigest, digest: pinnedDigest),
            storeImage("docker.io/library/nginx:1.29", digest: "sha256:nginx"),
            storeImage("sha256:" + String(repeating: "a", count: 64), digest: "sha256:used-dangling"))
        await f.nativeUser("apple-cli", digest: "sha256:used-dangling")
        await f.runtime.setGarbageBytes(4096)

        let (subscription, stream) = await f.gateway.imagePruneEvents()
        let result = try imagesDeleted(try await f.prune(prefix: prefix))
        await f.gateway.finishImagePruneEvents(subscription)
        #expect(
            result.entries == [
                ["Untagged": .string(danglingDigest)], ["Deleted": .string(danglingDigest)],
                ["Untagged": .string("docker.io/library/redis@" + pinnedDigest)], ["Deleted": .string(pinnedDigest)],
            ])
        #expect(result.reclaimed == 4096)
        #expect(await f.runtime.garbageCollections == 1)
        #expect(
            await f.names == [
                "docker.io/library/alpine:3.22", "docker.io/library/nginx:1.29",
                "sha256:" + String(repeating: "a", count: 64),
            ])
        var events: [JSON] = []
        for await event in stream { events.append(event) }
        #expect(events.map { $0["Action"].string } == ["untag", "delete", "untag", "delete", "prune"])
        #expect(events.last?["Actor"] == ["ID": "", "Attributes": ["reclaimed": .string(String(result.reclaimed))]])
        #expect(events[0]["Actor"]["ID"].string == danglingDigest)
        #expect(events[0]["Actor"]["Attributes"]["name"].string == danglingDigest)
        #expect(try imagesDeleted(try await f.prune(prefix: prefix)).entries.isEmpty)
    }
}

@Test(arguments: [JSON.array(["false"]), JSON.array(["0"]), JSON.object(["false": true])])
func imagePruneAllKeepsImagesUsedByAnyContainerAndInfrastructure(dangling: JSON) async throws {
    try await withImagePruneFixture { (f) async throws in
        await f.add(
            storeImage("docker.io/library/nginx:1.29", digest: "sha256:nginx"),
            storeImage("docker.io/library/nginx:latest", digest: "sha256:nginx"),
            storeImage("docker.io/library/redis:8", digest: "sha256:redis"),
            storeImage("docker.io/library/redis:latest", digest: "sha256:redis"),
            storeImage("docker.io/library/postgres:18", digest: "sha256:postgres"),
            storeImage("example.com/dockair-vminit:0.42.0-io", digest: "sha256:custom-init"),
            storeImage("ghcr.io/apple/containerization/vminit:0.47.0", digest: "sha256:stock-init"),
            storeImage("ghcr.io/apple/container-builder-shim/builder:0.13.1", digest: "sha256:builder"))
        await f.runtime.setInfrastructure(["example.com/dockair-vminit:0.42.0-io"])
        // One tag in use keeps every reference to that image, as in Docker.
        await f.nativeUser("apple-redis", reference: "docker.io/library/redis:8")
        // DockAir's own created container uses the alpine fixture by digest.
        let created = await f.gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=alpine-user",
                body: JSON.object(["Image": "alpine:3.22"]).data()))
        try #require(created.status == 201)

        let result = try imagesDeleted(try await f.prune(["dangling": dangling]))
        #expect(
            result.entries == [
                ["Untagged": "docker.io/library/nginx:1.29"], ["Untagged": "docker.io/library/nginx:latest"],
                ["Deleted": "sha256:nginx"], ["Untagged": "docker.io/library/postgres:18"],
                ["Deleted": "sha256:postgres"],
            ])
        #expect(
            await f.names == [
                "docker.io/library/alpine:3.22", "docker.io/library/redis:8", "docker.io/library/redis:latest",
                "example.com/dockair-vminit:0.42.0-io", "ghcr.io/apple/containerization/vminit:0.47.0",
                "ghcr.io/apple/container-builder-shim/builder:0.13.1",
            ])
    }
}

@Test func imagePruneDanglingModeKeepsImagesWithAnyTag() async throws {
    try await withImagePruneFixture { (f) async throws in
        await f.add(
            storeImage("docker.io/library/redis:8", digest: pinnedDigest),
            storeImage("docker.io/library/redis@" + pinnedDigest, digest: pinnedDigest))
        #expect(try imagesDeleted(try await f.prune()).entries.isEmpty)
        #expect(await f.names.contains("docker.io/library/redis@" + pinnedDigest))
    }
}

@Test(arguments: [
    (JSON.object(["until": ["2001-01-01T00:00:00Z"]]), ["sha256:boundary", "sha256:old"]),
    (JSON.object(["until": ["2000-06-01T00:00:00Z"]]), ["sha256:old"]),
    (JSON.object(["label": ["team=blue"]]), ["sha256:boundary", "sha256:old"]),
    (JSON.object(["label!": ["team=blue"]]), ["sha256:recent", "sha256:undated"]),
    (JSON.object(["label": ["team=blue"], "until": ["2000-06-01T00:00:00Z"]]), ["sha256:old"]),
])
func imagePruneUntilAndLabelsUseImageConfig(filters: JSON, expected: [String]) async throws {
    try await withImagePruneFixture { (f) async throws in
        await f.add(
            storeImage(
                "example.com/old:1", digest: "sha256:old", created: "2000-01-01T00:00:00Z", labels: ["team": "blue"]),
            storeImage(
                "example.com/boundary:1", digest: "sha256:boundary", created: "2001-01-01T00:00:00.000000000Z",
                labels: ["team": "blue"]),
            storeImage("example.com/recent:1", digest: "sha256:recent", created: "9999-12-31T23:59:59Z"),
            storeImage("example.com/undated:1", digest: "sha256:undated", created: nil))
        await f.nativeUser("alpine-user", digest: "sha256:fixture")
        var all = filters
        all["dangling"] = ["false"]
        let entries = try imagesDeleted(try await f.prune(all)).entries
        #expect(entries.compactMap { $0["Deleted"].string.isEmpty ? nil : $0["Deleted"].string } == expected)
    }
}

@Test(arguments: [
    (JSON.object(["reference": ["nginx"]]), 501),
    (JSON.object(["dangling": ["maybe"]]), 400),
    (JSON.object(["dangling": ["True"]]), 400),
    (JSON.object(["dangling": ["true", "false"]]), 400),
    (JSON.object(["dangling": ["true": false]]), 400),
    (JSON.object(["until": ["yesterday"]]), 400),
    (JSON.object(["label": [""]]), 400),
    (JSON.object(["dangling": "false"]), 400),
])
func imagePruneRejectsInvalidFiltersBeforeAnyEffect(filters: JSON, status: Int) async throws {
    try await withImagePruneFixture { (f) async throws in
        await f.add(storeImage(danglingDigest, digest: danglingDigest))
        #expect(try await f.prune(filters).status == status)
        #expect(try await f.prune(extra: "?force=1").status == 400)
        #expect(try await f.prune(body: Data("{}".utf8)).status == 400)
        #expect(await f.runtime.untagged.isEmpty)
        #expect(await f.runtime.garbageCollections == 0)
    }
}

@Test func imagePruneAcceptsRedundantTrueSpellings() async throws {
    try await withImagePruneFixture { (f) async throws in
        await f.add(storeImage(danglingDigest, digest: danglingDigest))
        let result = try imagesDeleted(try await f.prune(["dangling": ["1", "true"]]))
        #expect(result.entries.count == 2)
    }
}

@Test func imagePruneFailureStopsAndStillCollectsCommittedUntags() async throws {
    try await withImagePruneFixture { (f) async throws in
        await f.add(
            storeImage("example.com/a:1", digest: "sha256:a"), storeImage("example.com/b:1", digest: "sha256:b"),
            storeImage("example.com/c:1", digest: "sha256:c"))
        await f.nativeUser("alpine-user", digest: "sha256:fixture")
        await f.runtime.failDelete("example.com/b:1")
        let response = try await f.prune(["dangling": ["false"]])
        #expect(response.status == 502)
        #expect(try JSON.decode(response.body)["message"].string.contains("after 1 completed untags"))
        #expect(await f.runtime.untagged == ["example.com/a:1"])
        #expect(await f.runtime.garbageCollections == 1)
        #expect(await f.names == ["docker.io/library/alpine:3.22", "example.com/b:1", "example.com/c:1"])
        #expect(await f.gateway.eventHistory.events.filter { $0["Action"] == "prune" }.isEmpty)
    }
}

@Test func imagePruneFailedFinalCollectionDoesNotReportCompletion() async throws {
    try await withImagePruneFixture { (f) async throws in
        await f.add(storeImage(danglingDigest, digest: danglingDigest))
        await f.runtime.failGarbageCollection()
        #expect(try await f.prune().status == 502)
        let events = await f.gateway.eventHistory.events.filter { $0["Type"] == "image" }
        #expect(events.map { $0["Action"].string } == ["untag", "delete"])
    }
}

@Test func imagePruneReclaimsContentOrphanedByEarlierRemoval() async throws {
    try await withImagePruneFixture { (f) async throws in
        await f.runtime.setGarbageBytes(1_048_576)
        let result = try imagesDeleted(try await f.prune())
        #expect(result.entries.isEmpty)
        #expect(result.reclaimed == 1_048_576)
        let summaries = await f.gateway.eventHistory.events.filter { $0["Type"] == "image" && $0["Action"] == "prune" }
        #expect(summaries.map { $0["Actor"] } == [["ID": "", "Attributes": ["reclaimed": "1048576"]]])
    }
}

@Test func danglingImagesIncludeDigestOnlyReferences() async throws {
    #expect(imageIsDangling(storeImage("docker.io/library/redis@" + pinnedDigest, digest: pinnedDigest)))
    #expect(imageIsDangling(storeImage(danglingDigest, digest: danglingDigest)))
    #expect(!imageIsDangling(storeImage("docker.io/library/redis:8@" + pinnedDigest, digest: pinnedDigest)))
    #expect(!imageIsDangling(storeImage("localhost:5000/team/app:1", digest: "sha256:app")))
    #expect(imageIsDangling(storeImage("localhost:5000/team/app", digest: "sha256:app")))
}

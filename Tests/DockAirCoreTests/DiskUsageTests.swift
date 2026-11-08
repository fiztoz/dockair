import Foundation
import Testing

@testable import DockAirCore

private func usageImage(_ name: String, digest: String) -> JSON {
    [
        "configuration": [
            "name": .string(name), "creationDate": "2026-09-08T00:00:00Z", "descriptor": ["digest": .string(digest)],
        ],
        "variants": [
            [
                "platform": ["os": "linux", "architecture": "arm64"], "size": 1,
                "config": ["config": [:], "rootfs": ["type": "layers", "diff_ids": []]],
            ]
        ],
    ]
}

private struct DiskUsageFixture: Sendable {
    let store: Store
    let runtime: FixtureRuntime
    let gateway: Gateway

    func df(_ query: String = "", prefix: String = "/v1.45") async throws -> JSON {
        let response = await gateway.handle(try Request(method: "GET", uri: prefix + "/system/df" + query))
        try #require(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
        return try JSON.decode(response.body)
    }
}

private func withDiskUsageFixture(_ body: (DiskUsageFixture) async throws -> Void) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    await gateway.reconcile()
    do {
        try await body(DiskUsageFixture(store: store, runtime: runtime, gateway: gateway))
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

/// Docker CLI 29's legacy reclaimable formula for images.
private func cliImageReclaimable(_ images: [JSON]) -> Int64 {
    images.filter { $0["Containers"].int == 0 && $0["SharedSize"].int != -1 }
        .reduce(0) { $0 + $1["Size"].int - $1["SharedSize"].int }
}

@Test func diskUsageImagesReportFootprintSharedBytesAndUsers() async throws {
    try await withDiskUsageFixture { (f) async throws in
        // The fixture's alpine image (sha256:fixture) shares a base blob with redis.
        await f.runtime.addImage(usageImage("docker.io/library/redis:8", digest: "sha256:redis"))
        await f.runtime.addImage(usageImage("docker.io/library/redis:latest", digest: "sha256:redis"))
        await f.runtime.addImage(usageImage("example.com/solo:1", digest: "sha256:solo"))
        await f.runtime.setDiskBlobs("sha256:fixture", ["base": 100, "alpine": 50])
        await f.runtime.setDiskBlobs("sha256:redis", ["base": 100, "redis": 30])
        await f.runtime.setDiskBlobs("sha256:solo", ["solo": 20])
        await f.runtime.setOrphanBytes(5)
        let created = await f.gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=user", body: JSON.object(["Image": "alpine:3.22"]).data()
            ))
        try #require(created.status == 201)

        let usage = try await f.df()
        #expect(usage["LayersSize"] == 205)
        let images = Dictionary(uniqueKeysWithValues: usage["Images"].array.map { ($0["Id"].string, $0) })
        #expect(images["sha256:fixture"]?["Size"] == 150)
        #expect(images["sha256:fixture"]?["SharedSize"] == 100)
        #expect(images["sha256:fixture"]?["Containers"] == 1)
        #expect(images["sha256:redis"]?["Size"] == 130)
        #expect(images["sha256:redis"]?["SharedSize"] == 100)
        #expect(images["sha256:redis"]?["Containers"] == 0)
        #expect(images["sha256:redis"]?["RepoTags"] == ["docker.io/library/redis:8", "docker.io/library/redis:latest"])
        #expect(images["sha256:solo"]?["SharedSize"] == 0)
        // Removing redis and solo frees their unique 30 + 20 bytes.
        #expect(cliImageReclaimable(usage["Images"].array) == 50)
        // One baseline plus two scans per image ID.
        #expect(await f.runtime.diskUsageCalls == 7)
    }
}

@Test func diskUsageContainersAndVolumesCarryNativeSizesAndReferences() async throws {
    try await withDiskUsageFixture { (f) async throws in
        let created = await f.gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=sized",
                body: JSON.object([
                    "Image": "alpine:3.22", "HostConfig": ["Binds": ["data:/data"]], "Volumes": ["/anon": [:]],
                ]).data()))
        try #require(created.status == 201)
        let record = try f.store.container("sized")
        await f.runtime.setContainerSize(record.runtimeName, 4096)
        let volume = await f.gateway.handle(
            try Request(method: "POST", uri: "/volumes/create", body: JSON.object(["Name": "spare"]).data()))
        try #require(volume.status == 201)

        let usage = try await f.df("?type=container&type=volume")
        #expect(Set(usage.object.keys) == ["Containers", "Volumes"])
        let container = try #require(usage["Containers"].array.first)
        #expect(container["SizeRw"] == 4096)
        #expect(container["SizeRootFs"] == 4096)
        #expect(container["Names"] == ["/sized"])
        let volumes = Dictionary(uniqueKeysWithValues: usage["Volumes"].array.map { ($0["Name"].string, $0) })
        #expect(volumes["data"]?["UsageData"]["RefCount"] == 1)
        #expect(volumes["spare"]?["UsageData"]["RefCount"] == 0)
        // The anonymous ext4 volume's sparse image holds journal blocks.
        let anonymous = try #require(record.mounts.first { $0.anonymous }?.name)
        #expect((volumes[anonymous]?["UsageData"]["Size"].int ?? 0) > 0)
    }
}

@Test func diskUsageTypeSelectionFollowsTheAPIVersion() async throws {
    try await withDiskUsageFixture { (f) async throws in
        let volumes = try await f.df("?type=volume")
        #expect(Set(volumes.object.keys) == ["Volumes"])
        let cache = try await f.df("?type=build-cache&verbose=1")
        #expect(cache == ["BuildCache": []])
        // API 1.41 predates `type` and always reports every object kind,
        // plus Moby's deprecated BuilderSize total.
        let legacy = try await f.df("?type=volume", prefix: "/v1.41")
        #expect(
            Set(legacy.object.keys) == ["LayersSize", "Images", "Containers", "Volumes", "BuildCache", "BuilderSize"])
        #expect(legacy["BuilderSize"] == 0)
        #expect(await f.gateway.handle(try Request(method: "GET", uri: "/system/df?type=layers")).status == 400)
        #expect(await f.gateway.handle(try Request(method: "GET", uri: "/system/df?all=1")).status == 400)
    }
}

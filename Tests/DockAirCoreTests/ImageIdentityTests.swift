import Foundation
import Testing

@testable import DockAirCore

private let identityID = "sha256:" + String(repeating: "a", count: 64)
private let identityOtherID = "sha256:" + String(repeating: "c", count: 64)
private let identityTag1 = "docker.io/library/alpine:one"
private let identityTag2 = "docker.io/library/alpine:two"
private let identityDigest = "docker.io/library/alpine@sha256:" + String(repeating: "b", count: 64)
private let identityOtherTag = "docker.io/library/busybox:latest"
// Docker reports familiar names.
private let identityName1 = "alpine:one"
private let identityName2 = "alpine:two"
private let identityPinned = "alpine@sha256:" + String(repeating: "b", count: 64)
private let identityOtherName = "busybox:latest"

private func identitySnapshot(_ reference: String, id: String) -> JSON {
    [
        "buildReference": .string(reference),
        "configuration": [
            "name": .string(reference), "creationDate": "2026-09-08T00:00:00Z",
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

private func withIdentityGateway(_ body: (Gateway) async throws -> Void) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.setImageListSnapshots([
        identitySnapshot(identityTag1, id: identityID),
        identitySnapshot(identityTag2, id: identityID),
        identitySnapshot(identityDigest, id: identityID),
        identitySnapshot(identityOtherTag, id: identityOtherID),
    ])
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    do {
        try await body(gateway)
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

private func identityRequest(_ reference: String, query: String = "") throws -> Request {
    try Request(method: "GET", uri: "/images/\(reference)/json\(query)")
}

private func identityHarness(_ inventory: [JSON], _ body: (Gateway, FixtureRuntime) async throws -> Void) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.setImageListSnapshots(inventory)
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    do {
        try await body(gateway, runtime)
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

@Test func imageInfoCountsDistinctDescriptorIDs() async throws {
    try await withIdentityGateway { gateway in
        let response = await gateway.handle(try Request(method: "GET", uri: "/info"))
        try #require(response.status == 200)
        let info = try JSON.decode(response.body)
        #expect(info["Images"].int == 2)
    }
}

@Test func imageIdentityInfoEmptyDuplicateAndMalformed() async throws {
    for (inventory, status, count) in [
        ([JSON](), 200, 0),
        ([identitySnapshot(identityTag1, id: identityID), identitySnapshot(identityTag2, id: identityID)], 200, 1),
        ([identitySnapshot(identityTag1, id: "")], 502, 0),
        ([JSON.object([:])], 502, 0),
        ([JSON.object(["configuration": ["descriptor": ["digest": 42]]])], 502, 0),
    ] {
        try await identityHarness(inventory) { gateway, runtime in
            let response = await gateway.handle(try Request(method: "GET", uri: "/info"))
            #expect(response.status == status)
            if status == 200 {
                let info = try JSON.decode(response.body)
                #expect(info["Images"].int == count)
            }
            let snapshots = await runtime.imagesCallCount
            let lookups = await runtime.imageLookups
            #expect(snapshots == 1)
            #expect(lookups.isEmpty)
        }
    }
}

@Test func imageIdentityInspectSortedDeduplicatedAndCounters() async throws {
    let entries = [
        identitySnapshot(identityTag2, id: identityID), identitySnapshot(identityDigest, id: identityID),
        identitySnapshot(identityTag1, id: identityID), identitySnapshot(identityTag1, id: identityID),
        identitySnapshot(identityOtherTag, id: identityOtherID),
    ]
    for inventory in [entries, Array(entries.reversed())] {
        for reference in [identityTag1, identityDigest, identityID, String(repeating: "a", count: 12)] {
            try await identityHarness(inventory) { gateway, runtime in
                let response = await gateway.handle(try identityRequest(reference))
                try #require(response.status == 200)
                let image = try JSON.decode(response.body)
                #expect(image["Id"].string == identityID)
                #expect(image["RepoTags"].array.map(\.string) == [identityName1, identityName2])
                #expect(image["RepoDigests"].array.map(\.string) == [identityPinned])
                let snapshots = await runtime.imagesCallCount
                let lookups = await runtime.imageLookups
                let accounting = await runtime.diskUsageCalls
                #expect(snapshots == 1)
                #expect(lookups.count == 1)
                #expect(accounting == 0)
            }
        }
    }
}

@Test func imageIdentityInspectMetadataAndAbsentSnapshot() async throws {
    for inventory in [
        [identitySnapshot(identityTag1, id: identityID)], [identitySnapshot(identityOtherTag, id: identityOtherID)],
    ] {
        try await identityHarness(inventory) { gateway, runtime in
            let resolved: JSON = [
                "configuration": [
                    "name": .string(identityTag1), "creationDate": "2020-01-02T03:04:05Z",
                    "descriptor": ["digest": .string(identityID)],
                ],
                "variants": [
                    [
                        "platform": ["os": "linux", "architecture": "arm64"], "size": 2048,
                        "config": ["config": [:], "rootfs": ["type": "layers", "diff_ids": []]],
                    ]
                ],
            ]
            await runtime.setImageLookupOverrides([identityTag1: resolved])
            let response = await gateway.handle(try identityRequest(identityTag1))
            try #require(response.status == 200)
            let image = try JSON.decode(response.body)
            #expect(image["Size"].int == 2048)
            #expect(
                image["RepoTags"].array.map(\.string)
                    == (inventory.count == 1
                        && inventory[0]["configuration"]["descriptor"]["digest"].string == identityID
                        ? [identityName1] : []))
            #expect(image["RepoDigests"].array.isEmpty)
            let snapshots = await runtime.imagesCallCount
            let lookups = await runtime.imageLookups
            let accounting = await runtime.diskUsageCalls
            #expect(snapshots == 1)
            #expect(lookups == [identityTag1])
            #expect(accounting == 0)
        }
    }
}

@Test func imageIdentityInspectErrorsAndMovingTag() async throws {
    let ambiguousID = "sha256:" + String(repeating: "a", count: 12) + String(repeating: "b", count: 52)
    let base = [identitySnapshot(identityTag1, id: identityID), identitySnapshot(identityTag2, id: ambiguousID)]
    for (reference, inventory, status) in [
        (String(repeating: "a", count: 12), base, 409), (String(repeating: "d", count: 12), base, 404),
    ] {
        try await identityHarness(inventory) { gateway, runtime in
            let response = await gateway.handle(try identityRequest(reference))
            #expect(response.status == status)
            let snapshots = await runtime.imagesCallCount
            let lookups = await runtime.imageLookups
            #expect(snapshots == 1)
            #expect(lookups.isEmpty)
        }
    }
    try await identityHarness([identitySnapshot(identityTag1, id: identityID)]) { gateway, runtime in
        await runtime.setImageLookupOverrides([identityTag1: identitySnapshot(identityTag1, id: identityOtherID)])
        let response = await gateway.handle(try identityRequest(identityID))
        #expect(response.status == 409)
        let failure = try JSON.decode(response.body)
        #expect(failure["message"].string == "image reference changed during ID lookup")
        let lookups = await runtime.imageLookups
        let snapshots = await runtime.imagesCallCount
        #expect(lookups == [identityTag1])
        #expect(snapshots == 1)
    }
    for malformed: JSON in [
        ["configuration": ["descriptor": ["digest": ""]]], ["configuration": ["descriptor": ["digest": 42]]], [:],
    ] {
        try await identityHarness([identitySnapshot(identityTag1, id: identityID)]) { gateway, runtime in
            await runtime.setImageLookupOverrides([identityTag1: malformed])
            let response = await gateway.handle(try identityRequest(identityTag1))
            #expect(response.status == 502)
        }
        try await identityHarness([malformed]) { gateway, runtime in
            await runtime.setImageLookupOverrides([identityTag1: identitySnapshot(identityTag1, id: identityID)])
            let response = await gateway.handle(try identityRequest(identityTag1))
            #expect(response.status == 502)
        }
    }
    try await identityHarness([identitySnapshot(identityTag1, id: identityID)]) { gateway, runtime in
        let response = await gateway.handle(try identityRequest(identityTag1, query: "?platform=linux/amd64"))
        #expect(response.status == 404)
        let snapshots = await runtime.imagesCallCount
        #expect(snapshots == 0)
    }
}

@Test func imageIdentityIDInspectUsesExactStoreReference() async throws {
    let display = "alpine:one"
    let storeReference = "registry.example.test/team/alpine:one"
    var entry = identitySnapshot(display, id: identityID)
    entry["buildReference"] = .string(storeReference)
    try await identityHarness([entry]) { gateway, runtime in
        await runtime.setImageLookupOverrides([storeReference: entry])
        let response = await gateway.handle(try identityRequest(identityID))
        try #require(response.status == 200)
        let image = try JSON.decode(response.body)
        let lookups = await runtime.imageLookups
        let snapshots = await runtime.imagesCallCount
        #expect(lookups == [storeReference])
        #expect(snapshots == 1)
        #expect(image["Id"].string == identityID)
        #expect(image["RepoTags"].strings == [display])
    }
}

@Test func imageInspectProjectsReferencesByDescriptorID() async throws {
    try await withIdentityGateway { gateway in
        for reference in [identityTag1, identityID] {
            let response = await gateway.handle(try Request(method: "GET", uri: "/images/\(reference)/json"))
            try #require(response.status == 200)
            let image = try JSON.decode(response.body)
            #expect(image["Id"].string == identityID)
            #expect(Set(image["RepoTags"].array.map(\.string)) == Set([identityName1, identityName2]))
            #expect(Set(image["RepoDigests"].array.map(\.string)) == Set([identityPinned]))
        }
        let response = await gateway.handle(try Request(method: "GET", uri: "/images/\(identityOtherTag)/json"))
        try #require(response.status == 200)
        let other = try JSON.decode(response.body)
        #expect(other["Id"].string == identityOtherID)
        #expect(Set(other["RepoTags"].array.map(\.string)) == Set([identityOtherName]))
        #expect(other["RepoDigests"].array.isEmpty)
    }
}

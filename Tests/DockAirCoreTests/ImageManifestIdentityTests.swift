import CryptoKit
import Foundation
import Testing

@testable import DockAirCore

private let manifestTag = "local/checkout:dev"
private let arm: JSON = ["os": "linux", "architecture": "arm64"]
private let amd: JSON = ["os": "linux", "architecture": "amd64"]

private func childManifest(_ digit: Character, for platform: JSON) -> JSON {
    [
        "digest": .string("sha256:" + String(repeating: digit, count: 64)), "size": 314,
        "platform": platform, "mediaType": "application/vnd.oci.image.manifest.v1+json",
    ]
}

private func indexedImage(_ children: [JSON], note: String = "") throws -> (image: JSON, root: JSON, blob: Data) {
    let index: JSON = [
        "schemaVersion": 2, "manifests": .array(children), "annotations": ["example.note": .string(note)],
    ]
    let blob = try index.data()
    let hash = SHA256.hash(data: blob).map { String(format: "%02x", $0) }.joined()
    let root: JSON = [
        "digest": .string("sha256:" + hash), "size": .integer(Int64(blob.count)),
        "mediaType": "application/vnd.oci.image.index.v1+json",
    ]
    let variants = children.map { child -> JSON in
        [
            "digest": child["digest"], "platform": child["platform"], "size": 9999,
            "config": ["config": ["Cmd": ["sleep", "30"]], "rootfs": ["type": "layers", "diff_ids": []]],
        ]
    }
    return (
        ["configuration": ["name": .string(manifestTag), "descriptor": root], "variants": .array(variants)], root, blob
    )
}

@Test func imageManifestIdentitySelectsOnlyOneRunnablePlatformAndVerifiesTheIndexBytes() async throws {
    let runtime = FixtureRuntime()
    let v8: JSON = ["os": "linux", "architecture": "arm64", "variant": "v8"]
    let armChild = childManifest("a", for: v8)
    let amdChild = childManifest("b", for: amd)
    let unknown = childManifest("c", for: ["os": "unknown", "architecture": "unknown"])
    let wrapped = try indexedImage([unknown, armChild, amdChild])
    await runtime.useImageBlobs([wrapped.root["digest"].string: wrapped.blob])
    #expect(try await runnableImageManifest(root: wrapped.root, platform: arm, runtime: runtime) == armChild)
    #expect(try await runnableImageManifest(root: wrapped.root, platform: amd, runtime: runtime) == amdChild)
    let laterARM: JSON = ["os": "linux", "architecture": "arm64", "variant": "v9"]
    #expect(try await runnableImageManifest(root: wrapped.root, platform: laterARM, runtime: runtime) == nil)

    var attestation = armChild
    attestation["annotations"] = ["vnd.docker.reference.type": "attestation-manifest"]
    for entries in [[armChild, childManifest("c", for: arm)], [attestation], [unknown], [amdChild]] {
        let image = try indexedImage(entries)
        await runtime.useImageBlobs([image.root["digest"].string: image.blob])
        #expect(try await runnableImageManifest(root: image.root, platform: arm, runtime: runtime) == nil)
    }
    var corrupt = wrapped.blob
    corrupt[0] ^= 1
    await runtime.useImageBlobs([wrapped.root["digest"].string: corrupt])
    #expect(try await runnableImageManifest(root: wrapped.root, platform: arm, runtime: runtime) == nil)
}

@Test func imageManifestIdentityTracksTheRootUsedByNativeCreateAcrossRetagsAndStoreReload() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory)
    let gateway = Gateway(store: store, runtime: runtime)
    let before = childManifest("a", for: arm)
    let after = childManifest("b", for: arm)
    let original = try indexedImage([before])
    let replacement = try indexedImage([after])
    await runtime.setImageLookupOverrides([manifestTag: original.image])
    await runtime.useImageBlobs([
        original.root["digest"].string: original.blob, replacement.root["digest"].string: replacement.blob,
    ])
    func get(_ path: String) async throws -> JSON {
        let reply = await gateway.handle(try Request(method: "GET", uri: path))
        try #require(reply.status == 200)
        return try JSON.decode(reply.body)
    }
    let imagePath = "/images/" + manifestTag + "/json"
    #expect(try await get(imagePath)["ImageManifestDescriptor"] == .null)
    #expect(await runtime.imageBlobReads == 0)
    let selected = try await get(imagePath + "?platform=linux/arm64&dockairManifest=1")
    #expect(selected["ImageManifestDescriptor"] == before && selected["Id"] == original.root["digest"])
    var mislabeled = original.image
    var inconsistent = mislabeled["variants"].array
    inconsistent[0]["digest"] = after["digest"]
    mislabeled["variants"] = .array(inconsistent)
    await runtime.setImageLookupOverrides([manifestTag: mislabeled])
    #expect(try await get(imagePath + "?dockairManifest=1")["ImageManifestDescriptor"] == .null)
    await runtime.setImageLookupOverrides([manifestTag: original.image])
    let config: JSON = ["Image": .string(manifestTag), "HostConfig": ["NetworkMode": "none"]]
    let request = try Request(
        method: "POST", uri: "/containers/create?name=racing&dockairManifest=1", body: config.data())
    await runtime.pauseCreate(failing: false)
    let create = Task { await gateway.handle(request) }
    do {
        try await eventually { await runtime.createPending }
        await runtime.setImageLookupOverrides([manifestTag: replacement.image])
    } catch {
        await runtime.releaseCreate()
        _ = await create.value
        throw error
    }
    await runtime.releaseCreate()
    let created = await create.value
    try #require(created.status == 201, "\(String(decoding: created.body, as: UTF8.self))")
    let id = try JSON.decode(created.body)["Id"].string
    await runtime.setImageLookupOverrides([manifestTag: original.image])
    let entry = try await get("/containers/" + id + "/json")
    #expect(entry["Image"] == replacement.root["digest"] && entry["ImageManifestDescriptor"] == after)
    #expect(try await get(imagePath + "?dockairManifest=true")["ImageManifestDescriptor"] == before)
    let persisted = try Data(contentsOf: URL(fileURLWithPath: directory + "/state.json"))
    let saved = try #require(JSONDecoder().decode(Snapshot.self, from: persisted).containers[id])
    #expect(saved.imageManifest?.root == replacement.root["digest"].string && saved.imageManifest?.descriptor == after)
    var native = try await runtime.container(saved.runtimeName)
    native["configuration"]["platform"] = amd
    #expect(containerInspect(saved, native, networks: [:])["ImageManifestDescriptor"] == .null)
    native["configuration"]["platform"] = arm
    native["configuration"]["image"]["descriptor"] = original.root
    #expect(containerInspect(saved, native, networks: [:])["ImageManifestDescriptor"] == .null)
    native["configuration"]["image"]["descriptor"] = replacement.root
    native["configuration"]["labels"]["io.dockair.id"] = "somebody-else"
    #expect(containerInspect(saved, native, networks: [:])["ImageManifestDescriptor"] == .null)

    let reads = await runtime.imageBlobReads
    let plain = await gateway.handle(
        try Request(method: "POST", uri: "/containers/create?name=ordinary", body: config.data()))
    #expect(plain.status == 201)
    #expect(try await get("/containers/ordinary/json")["ImageManifestDescriptor"] == .null)
    #expect(await runtime.imageBlobReads == reads)
    await gateway.closeStreams()
}

import CryptoKit
import Foundation

/// A container's immutable native index and the runnable child selected from that index.
struct ContainerImageManifest: Codable, Sendable {
    let root: String
    let descriptor: JSON

    func matches(_ native: JSON, owner: String) -> Bool {
        let config = native["configuration"]
        guard let platform = runnablePlatform(config["platform"]) else { return false }
        return config["labels"]["io.dockair.id"].string == owner
            && config["image"]["descriptor"]["digest"].string == root
            && platform == runnablePlatform(descriptor["platform"])
    }
}

private func runnablePlatform(_ platform: JSON) -> String? {
    guard platform["os"] == "linux" else { return nil }
    switch platform["architecture"].string {
    case "amd64" where platform["variant"] == .null || platform["variant"] == "": return "linux/amd64"
    case "arm64" where platform["variant"] == .null || platform["variant"] == "" || platform["variant"] == "v8":
        return "linux/arm64"
    default: return nil
    }
}

/// Read the index by immutable digest. In particular, a container's tag may now point to a different index.
func runnableImageManifest(root: JSON, platform: JSON, runtime: any ContainerRuntime) async throws -> JSON? {
    guard let selected = runnablePlatform(platform), validBuildKitDescriptor(root),
        ["application/vnd.oci.image.index.v1+json", "application/vnd.docker.distribution.manifest.list.v2+json"]
            .contains(root["mediaType"].string)
    else { return nil }
    let digest = root["digest"].string
    let size = Int(root["size"].int)
    guard (1...(16 << 20)).contains(size), try await runtime.imageBlobSize(digest) == size else { return nil }
    var data = Data()
    while data.count < size {
        let count = min(65536, size - data.count)
        let part = try await runtime.imageBlob(digest, offset: Int64(data.count), length: count)
        guard part.count == count else { return nil }
        data.append(part)
    }
    let actualDigest = "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    guard actualDigest == digest else { return nil }
    let index = try JSON.decode(data)
    guard index["schemaVersion"] == 2 else { return nil }
    let candidates = index["manifests"].array.filter { runnablePlatform($0["platform"]) == selected }
    guard candidates.count == 1, let child = candidates.first, validBuildKitDescriptor(child),
        child["artifactType"] == .null, child["annotations"]["vnd.docker.reference.type"] != "attestation-manifest",
        ["application/vnd.oci.image.manifest.v1+json", "application/vnd.docker.distribution.manifest.v2+json"]
            .contains(child["mediaType"].string)
    else { return nil }
    return [
        "digest": child["digest"], "size": child["size"], "mediaType": child["mediaType"],
        "platform": child["platform"],
    ]
}

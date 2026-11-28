import Containerization
import ContainerizationError
import ContainerizationOCI
import CryptoKit
import Foundation
import NIOCore

/// Only locally generated explanations are safe to include in the Docker
/// stream. A registry or its token service can put credentials in remote errors.
enum RegistryPushRefusal: String, Error {
    case partialPin = "cannot narrow a digest-pinned image index"
    case noManifests = "none of the image's manifests are available locally"
    case differentPin = "local image index differs from the requested digest"
}

/// Stage every dependency by digest. A retry, concurrent reader or immutable-tag
/// registry must see the tag change only once, after the index is complete.
func pushRegistryImage(
    _ reference: Reference, root: Descriptor, contentStore: any ContentStore, client: any ContentClient
) async throws -> [String] {
    guard reference.tag != nil || reference.digest != nil else {
        throw invalid("registry push requires a tag or digest")
    }
    guard let content: any Content = try await contentStore.get(digest: root.digest) else {
        throw missing("local image index", root.digest)
    }
    var bytes = try content.data()
    func digest(_ data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    guard bytes.count == root.size, digest(bytes) == root.digest else {
        throw APIError(502, "local image index does not match its descriptor")
    }
    let index = try JSONDecoder().decode(ContainerizationOCI.Index.self, from: bytes)
    var missingDigests: Set<String> = []
    for manifest in index.manifests {
        let child: (any Content)? = try await contentStore.get(digest: manifest.digest)
        if child == nil { missingDigests.insert(manifest.digest) }
    }
    var platforms: [String] = []
    var descriptor = root
    var store: any ContentStore = contentStore
    if !missingDigests.isEmpty {
        // A single-platform pull keeps the source index, but has only the
        // selected platform's blobs. Keep present descriptors and annotations
        // byte-for-byte semantically, including unknown OCI extension fields.
        guard reference.digest == nil else { throw RegistryPushRefusal.partialPin }
        let present = index.manifests.filter { !missingDigests.contains($0.digest) }
        guard !present.isEmpty else { throw RegistryPushRefusal.noManifests }
        let knownPlatforms = present.compactMap { $0.platform?.description }
        platforms = Set(knownPlatforms).sorted()
        if knownPlatforms.count < present.count { platforms.append("unspecified") }
        var document = try JSON.decode(bytes)
        document["manifests"] = .array(
            document["manifests"].array.filter { !missingDigests.contains($0["digest"].string) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        bytes = try encoder.encode(document)
        descriptor = Descriptor(mediaType: root.mediaType, digest: digest(bytes), size: Int64(bytes.count))
        store = try PushIndexStore(base: contentStore, digest: descriptor.digest, bytes: bytes)
    }
    if let pinned = reference.digest, pinned != descriptor.digest {
        throw RegistryPushRefusal.differentPin
    }
    let operation = ImageStore.ExportOperation(name: reference.path, tag: "", contentStore: store, client: client)
    let staged = try await operation.export(index: descriptor, platforms: { _ in true })
    guard staged.digest == descriptor.digest else { throw APIError(502, "registry export changed the prepared index") }
    if let tag = reference.tag {
        let finalIndex = ByteBuffer(bytes: bytes)
        do {
            try await client.push(
                name: reference.path, ref: tag, descriptor: staged,
                streamGenerator: {
                    AsyncStream {
                        $0.yield(finalIndex)
                        $0.finish()
                    }
                }, progress: nil)
        } catch let error as ContainerizationError where error.code == .exists {
            // RegistryClient's HEAD verified that this tag already has the expected digest.
        }
    }
    return platforms
}

/// Overlay just the narrowed root in private storage. All configs, layers and
/// manifests remain in Apple's content store, with no writes or orphan blobs.
private struct PushIndexStore: ContentStore {
    let base: any ContentStore
    let digest: String
    let workspace: ArchiveWorkspace
    let path: URL

    init(base: any ContentStore, digest: String, bytes: Data) throws {
        self.base = base
        self.digest = digest
        workspace = try ArchiveWorkspace(parent: NSTemporaryDirectory())
        path = URL(fileURLWithPath: workspace.directory).appendingPathComponent("index.json")
        try bytes.write(to: path)
    }

    func get(digest: String) async throws -> (any Content)? {
        if digest == self.digest { return try LocalContent(path: path) }
        return try await base.get(digest: digest)
    }

    func get<T: Decodable>(digest: String) async throws -> T? {
        let content: (any Content)? = try await get(digest: digest)
        return try content?.decode()
    }

    private var readOnly: APIError { unsupported("mutation of an image push content view") }
    func delete(digests: [String]) async throws -> ([String], UInt64) { throw readOnly }
    func delete(keeping: [String]) async throws -> ([String], UInt64) { throw readOnly }
    func ingest(_ body: @Sendable @escaping (URL) async throws -> Void) async throws -> [String] { throw readOnly }
    func newIngestSession() async throws -> (id: String, ingestDir: URL) { throw readOnly }
    func completeIngestSession(_ id: String) async throws -> [String] { throw readOnly }
    func cancelIngestSession(_ id: String) async throws { throw readOnly }
    func totalAllocatedSize() async throws -> UInt64 { try await base.totalAllocatedSize() }
}

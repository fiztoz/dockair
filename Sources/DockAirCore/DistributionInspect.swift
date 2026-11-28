import ContainerizationExtras
import ContainerizationOCI
import Foundation

private let distributionMetadataLimit = 8 << 20

extension Gateway {
    func inspectDistribution(_ request: Request, name: String) async throws -> Response {
        try checkSaveName(name)
        guard !isDigestOnlyImageReference(name) else { throw invalid("distribution inspection requires a named image") }
        let normalized = try runtime.normalizeImageReference(name)
        let credentials = try DockerRegistryCredentials.header(request)
        _ = try credentials?.matching(normalized)
        let reference = try Reference.parse(normalized)
        guard let authority = reference.resolvedDomain, let url = URL(string: "https://" + authority),
            let host = url.host
        else { throw invalid("invalid registry authority") }
        let repository = reference.path
        let pin = reference.digest
        let selector = pin ?? reference.tag ?? "latest"
        let parent = store.directory
        do {
            let result = try await withTimeout(.seconds(30)) {
                let root: Descriptor
                let client: any ContentClient
                if let token = credentials?.token {
                    let workspace = try ArchiveWorkspace(parent: parent)
                    let oras = try await token.client(normalized, actions: "pull", workspace: workspace)
                    root = try await oras.resolve(selector)
                    client = oras
                } else {
                    // Match the pinned SDK's HTTPS retry policy. Its reference initializer fixes the
                    // response buffer at 4 MiB, below the limit accepted for registry metadata.
                    let registry = RegistryClient(
                        host: host, scheme: "https", port: url.port, authentication: credentials?.authentication,
                        retryOptions: RetryOptions(maxRetries: 3, retryInterval: 1_000_000_000) {
                            $0.status.code >= 500
                        },
                        bufferSize: distributionMetadataLimit,
                        tlsConfiguration: TLSUtils.makeEnvironmentAwareTLSConfiguration())
                    root = try await registry.resolve(name: repository, tag: selector)
                    client = registry
                }
                return try await distributionMetadata(root: root, pinnedDigest: pin) { descriptor in
                    try await client.fetchData(name: repository, descriptor: descriptor)
                }
            }
            return try Response(json: result)
        } catch is DeadlineExceeded {
            throw APIError(504, "HTTPS registry inspection timed out")
        } catch RegistryClient.Error.invalidStatus(_, let status, _) {
            switch status.code {
            case 401, 403: throw APIError(Int(status.code), "registry denied access to the requested image")
            case 404: throw missing("registry manifest", name)
            case 429: throw APIError(429, "registry rate limit exceeded")
            default: throw APIError(502, "HTTPS registry could not serve the requested image")
            }
        } catch let error as APIError {
            throw error
        } catch {
            // Registry error descriptions can include credentials or remote response bodies.
            throw APIError(502, "could not read image metadata from the HTTPS registry")
        }
    }
}

/// Distribution inspection reads the root and, for a single manifest, its config.
/// It must neither download layers nor install or prefer a local image with the same tag.
func distributionMetadata(
    root: Descriptor, pinnedDigest: String? = nil, fetch: (Descriptor) async throws -> Data
) async throws -> JSON {
    if let pinnedDigest, root.digest.lowercased() != pinnedDigest.lowercased() {
        throw APIError(502, "registry returned a different manifest than the requested digest")
    }
    func document(_ descriptor: Descriptor) async throws -> JSON {
        guard (0...Int64(distributionMetadataLimit)).contains(descriptor.size) else {
            throw APIError(502, "invalid registry metadata size")
        }
        let data = try await fetch(descriptor)
        guard data.count == descriptor.size else { throw APIError(502, "registry metadata size mismatch") }
        return try JSON.decode(data)
    }
    func platform(_ obj: JSON) -> JSON {
        // Image configs may also contain environment and history. Only project the OCI platform fields.
        .object(obj.object.filter { ["architecture", "os", "variant", "os.version", "os.features"].contains($0.key) })
    }
    let manifest = try await document(root)
    guard manifest["schemaVersion"] == 2 else { throw APIError(502, "invalid registry image manifest") }
    let platforms: [JSON]
    switch root.mediaType {
    case MediaTypes.index, MediaTypes.dockerManifestList:
        guard case .array(let children) = manifest["manifests"] else { throw APIError(502, "invalid registry index") }
        platforms = children.compactMap { child in
            guard case .object = child["platform"] else { return nil }
            return platform(child["platform"])
        }
    case MediaTypes.imageManifest, MediaTypes.dockerManifest:
        let config = try JSONDecoder().decode(Descriptor.self, from: manifest["config"].data())
        // As in Docker, a registry can serve a valid manifest but lack its platform config.
        if let image = try? await document(config), !image["os"].string.isEmpty || !image["architecture"].string.isEmpty
        {
            platforms = [platform(image)]
        } else {
            try Task.checkCancellation()
            platforms = []
        }
    default:
        throw unsupported("distribution inspection for this manifest media type")
    }
    return [
        "Descriptor": [
            "mediaType": .string(root.mediaType), "digest": .string(root.digest), "size": .integer(root.size),
        ],
        "Platforms": .array(platforms),
    ]
}

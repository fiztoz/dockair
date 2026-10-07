import Foundation
import NIOHTTP2

let buildKitContentPrefix = "/containerd.services.content.v1.Content/"
let buildKitFrontendPrefix = "/moby.buildkit.v1.frontend.LLBBridge/"

/// Source policy redirects exact native image references to a read-only OCI
/// store on the existing reverse session, preserving Dockerfile stage names.
actor BuildKitImages {
    private struct Session {
        let storeID: String
        let buildRef: String
        let policy: Data
        var descriptors: [String: JSON]
    }
    private var sessions: [String: Session] = [:]

    func rewrite(_ message: Data, images: [JSON]) throws -> (Data, String?) {
        var fields = try BuildKitField.parse(message)
        let frontend = fields.last { $0.number == 6 && $0.wire == 2 }?.string ?? ""
        let attributes = try fields.filter { $0.number == 7 && $0.wire == 2 }.map { field in
            try BuildKitField.parse(field.bytes)
        }
        let values = Dictionary(
            attributes.map { entry in
                (entry.last { $0.number == 1 }?.string ?? "", entry.last { $0.number == 2 }?.string ?? "")
            }, uniquingKeysWith: { _, last in last })
        guard
            frontend.isEmpty || frontend == "dockerfile.v0"
                || (frontend == "gateway.v0" && values["source"] == "dockerfile.v0"),
            values["image-resolve-mode"] != "pull",
            fields.allSatisfy({ ![2, 12].contains($0.number) || $0.bytes.isEmpty })
        else { return (message, nil) }
        let session = fields.last { $0.number == 5 && $0.wire == 2 }?.string ?? ""
        guard !session.isEmpty else { return (message, nil) }
        let buildRef = fields.last { $0.number == 1 && $0.wire == 2 }?.string ?? ""
        guard session.utf8.count <= 256, buildRef.utf8.count <= 256 else {
            throw invalid("native image build identifiers exceed 256 bytes")
        }
        guard sessions[session] == nil else { throw conflict("native image session is already active") }
        guard buildRef.isEmpty || !sessions.values.contains(where: { $0.buildRef == buildRef }) else {
            throw conflict("native image build reference is already active")
        }
        guard sessions.count < 32 else { throw APIError(503, "too many native image sessions") }
        let storeID = "dockair-native-" + newID()
        var descriptors: [String: JSON] = [:]
        var rules: [BuildKitField] = []
        var policyBytes = 0
        var selectors: Set<String> = []
        for image in images {
            let configuration = image["configuration"]
            let nativeReference = image["buildReference"].string
            let reference = (nativeReference.isEmpty ? configuration["name"].string : nativeReference)
                .replacingOccurrences(of: "registry-1.docker.io/", with: "docker.io/", options: .anchored)
            let descriptor = configuration["descriptor"]
            guard validBuildKitDescriptor(descriptor),
                !reference.hasPrefix("sha256:"), !reference.isEmpty, !reference.contains("*"),
                reference.utf8.count <= 4096
            else { continue }
            let repository = imageRepository(reference)
            let digest = descriptor["digest"].string
            let pinned = repository + "@" + digest
            let sources: [String]
            if reference.contains("@") {
                let parts = reference.split(separator: "@", omittingEmptySubsequences: false)
                guard parts.count == 2, !repository.isEmpty, !parts[0].hasSuffix(":"),
                    parts[1] == digest, !reference.contains("?"),
                    reference.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
                else { continue }
                // A stored digest reference must name this exact root. Never
                // substitute an index for a manifest, or expose a naked tag.
                sources = [reference, pinned]
            } else {
                sources = [reference, pinned, reference + "@" + digest]
            }
            let update = BuildKitField.encode([
                .string(1, "oci-layout://" + pinned),
                .init(
                    number: 2, wire: 2, bytes: BuildKitField.encode([.string(1, "oci.session"), .string(2, session)])),
                .init(number: 2, wire: 2, bytes: BuildKitField.encode([.string(1, "oci.store"), .string(2, storeID)])),
            ])
            for source in sources where selectors.insert(source).inserted {
                let selector = BuildKitField.encode([
                    .string(1, "^" + NSRegularExpression.escapedPattern(for: "docker-image://" + source) + "$"),
                    // EXACT keeps the original identifier during conversion.
                    // Anchored REGEX also avoids BuildKit 0.26.2's unsynchronized
                    // wildcard match cache, which can crash parallel LLB loads.
                    .init(number: 2, wire: 0, bytes: BuildKitField.varint(2)),
                ])
                let rule = BuildKitField.encode([
                    .init(number: 1, wire: 0, bytes: BuildKitField.varint(2)),
                    .init(number: 2, wire: 2, bytes: selector), .init(number: 3, wire: 2, bytes: update),
                ])
                policyBytes += rule.count + 8
                guard policyBytes <= 16 << 20 else { throw APIError(413, "native image policy exceeds BuildKit limit") }
                rules.append(.init(number: 2, wire: 2, bytes: rule))
            }
            descriptors[descriptor["digest"].string] = descriptor
        }
        guard !descriptors.isEmpty else { return (message, nil) }
        fields.removeAll { $0.number == 12 }
        fields.append(
            .init(
                number: 12, wire: 2,
                bytes: BuildKitField.encode(
                    [
                        .init(number: 1, wire: 0, bytes: BuildKitField.varint(1))
                    ] + rules)))
        let rewritten = BuildKitField.encode(fields)
        guard rewritten.count <= 16 << 20 else { throw APIError(413, "native image contexts exceed BuildKit limit") }
        sessions[session] = Session(
            storeID: storeID, buildRef: buildRef,
            policy: fields.last { $0.number == 12 }!.bytes, descriptors: descriptors)
        return (rewritten, session)
    }

    /// Modern Buildx drives the Dockerfile through LLBBridge while Control.Solve
    /// holds the build open. Its nested requests carry the parent build ID.
    func rewriteFrontend(_ message: Data, path: String, buildRef: String) throws -> Data {
        guard !buildRef.isEmpty, let entry = sessions.values.first(where: { $0.buildRef == buildRef }) else {
            return message
        }
        var fields = try BuildKitField.parse(message)
        let policyField: Int
        switch path {
        case buildKitFrontendPrefix + "Solve":
            policyField = 15
            let attributes = try fields.filter { $0.number == 3 && $0.wire == 2 }.map {
                try BuildKitField.parse($0.bytes)
            }
            if attributes.contains(where: {
                $0.last { $0.number == 1 }?.string == "image-resolve-mode"
                    && $0.last { $0.number == 2 }?.string == "pull"
            }) {
                return message
            }
        case buildKitFrontendPrefix + "ResolveSourceMeta":
            policyField = 8
            if fields.last(where: { $0.number == 4 })?.string == "pull" { return message }
        case buildKitFrontendPrefix + "ResolveImageConfig":
            policyField = 8
            if fields.last(where: { $0.number == 3 })?.string == "pull" { return message }
        default: return message
        }
        guard !fields.contains(where: { $0.number == policyField && !$0.bytes.isEmpty }) else { return message }
        fields.append(.init(number: policyField, wire: 2, bytes: entry.policy))
        let rewritten = BuildKitField.encode(fields)
        guard rewritten.count <= 16 << 20 else { throw APIError(413, "native image policy exceeds BuildKit limit") }
        return rewritten
    }

    func owns(_ storeID: String) -> Bool { storeID.hasPrefix("dockair-native-") }

    /// A worker may already cache an index/manifest and request only its layers.
    /// Authorize their descriptors before forwarding the build, rather than
    /// depending on the worker fetching every ancestor through this session.
    func prepare(_ session: String, runtime: any ContainerRuntime) async throws {
        guard let entry = sessions[session] else { throw missing("build image session", session) }
        var pending = Array(entry.descriptors.values)
        var visited: Set<String> = []
        var metadataBytes: Int64 = 0
        while let descriptor = pending.popLast() {
            let digest = descriptor["digest"].string
            guard visited.insert(digest).inserted else { continue }
            let media = descriptor["mediaType"].string
            guard media.contains("manifest") || media == "application/vnd.oci.image.index.v1+json" else { continue }
            let size = descriptor["size"].int
            guard size <= 16 << 20, metadataBytes + size <= 64 << 20 else {
                throw APIError(413, "native image metadata exceeds build limit")
            }
            do {
                guard try await runtime.imageBlobSize(digest) == size else {
                    throw APIError(502, "native image metadata size changed")
                }
            } catch let error as APIError where error.status == 404 {
                // An index can include unpulled platforms. Their bytes still
                // remain unavailable; the worker selects the requested platform.
                continue
            }
            var data = Data()
            while data.count < size {
                try Task.checkCancellation()
                let count = min(65536, Int(size) - data.count)
                let part = try await runtime.imageBlob(digest, offset: Int64(data.count), length: count)
                guard part.count == count else { throw APIError(502, "native image metadata was truncated") }
                data.append(part)
            }
            metadataBytes += size
            pending += try discover(session: session, storeID: entry.storeID, descriptor: descriptor, data: data)
        }
    }

    func descriptor(session: String, storeID: String, digest: String) throws -> JSON {
        guard let entry = sessions[session], entry.storeID == storeID, let descriptor = entry.descriptors[digest]
        else { throw missing("build image blob", digest) }
        return descriptor
    }

    @discardableResult
    func discover(session: String, storeID: String, descriptor: JSON, data: Data) throws -> [JSON] {
        _ = try self.descriptor(session: session, storeID: storeID, digest: descriptor["digest"].string)
        let media = descriptor["mediaType"].string
        let children: [JSON]
        switch media {
        case "application/vnd.oci.image.index.v1+json", "application/vnd.docker.distribution.manifest.list.v2+json":
            children = try JSON.decode(data)["manifests"].array
        case "application/vnd.oci.image.manifest.v1+json", "application/vnd.docker.distribution.manifest.v2+json":
            let manifest = try JSON.decode(data)
            children = [manifest["config"]] + manifest["layers"].array
        default: return []
        }
        guard children.allSatisfy(validBuildKitDescriptor), children.count <= 10000,
            sessions[session]!.descriptors.count + children.count <= 100000
        else { throw invalid("invalid build image descriptors") }
        for child in children { sessions[session]?.descriptors[child["digest"].string] = child }
        return children
    }

    func finish(_ session: String?) {
        if let session { sessions.removeValue(forKey: session) }
    }
}

func validBuildKitDescriptor(_ descriptor: JSON) -> Bool {
    let digest = descriptor["digest"].string
    guard digest.hasPrefix("sha256:"), digest.utf8.count == 71,
        digest.dropFirst(7).allSatisfy({ "0123456789abcdef".contains($0) }),
        case .integer(let size) = descriptor["size"], (0...(64 << 30)).contains(size)
    else { return false }
    return !descriptor["mediaType"].string.isEmpty
}

func serveBuildKitContent(
    path: String, message: Data, output: BuildKitWriter, images: BuildKitImages,
    session: String, storeID: String, runtime: any ContainerRuntime
) async throws {
    guard ["Info", "Read"].contains(String(path.dropFirst(buildKitContentPrefix.count))) else {
        throw unsupported("read-only native build content method")
    }
    let fields = try BuildKitField.parse(message)
    let digest = fields.last { $0.number == 1 && $0.wire == 2 }?.string ?? ""
    let descriptor = try await images.descriptor(session: session, storeID: storeID, digest: digest)
    let size = descriptor["size"].int
    guard try await runtime.imageBlobSize(digest) == size else { throw APIError(502, "native image blob size changed") }
    let media = descriptor["mediaType"].string
    if media.contains("manifest") || media == "application/vnd.oci.image.index.v1+json" {
        guard size <= 16 << 20 else { throw APIError(413, "image manifest exceeds 16 MiB") }
        var metadata = Data()
        while metadata.count < size {
            let count = min(65536, Int(size) - metadata.count)
            let part = try await runtime.imageBlob(digest, offset: Int64(metadata.count), length: count)
            guard part.count == count else { throw APIError(502, "native image blob read was truncated") }
            metadata.append(part)
        }
        try await images.discover(session: session, storeID: storeID, descriptor: descriptor, data: metadata)
    }
    if path.hasSuffix("/Info") {
        let info = BuildKitField.encode([
            .string(1, digest), .init(number: 2, wire: 0, bytes: BuildKitField.varint(UInt64(size))),
        ])
        let response = BuildKitField(number: 1, wire: 2, bytes: info).encoded
        try await output.write(buildKitData(BuildKitMessages.frame(response)))
        return
    }
    func integer(_ number: Int) throws -> Int64 {
        guard let field = fields.last(where: { $0.number == number && $0.wire == 0 }) else { return 0 }
        var value: UInt64 = 0
        for (index, byte) in field.bytes.enumerated() { value |= UInt64(byte & 127) << (index * 7) }
        guard value <= UInt64(Int64.max) else { throw invalid("invalid native image read range") }
        return Int64(value)
    }
    var offset = try integer(2)
    let requested = try integer(3)
    guard offset <= size, requested <= size - offset else { throw invalid("native image read exceeds blob") }
    let end = requested == 0 ? size : offset + requested
    while offset < end {
        try Task.checkCancellation()
        let count = Int(min(65536, end - offset))
        let data = try await runtime.imageBlob(digest, offset: offset, length: count)
        guard data.count == count else { throw APIError(502, "native image blob read was truncated") }
        let response = BuildKitField.encode([
            .init(number: 1, wire: 0, bytes: BuildKitField.varint(UInt64(offset))),
            .init(number: 2, wire: 2, bytes: data),
        ])
        try await output.write(buildKitData(BuildKitMessages.frame(response)))
        offset += Int64(count)
    }
}

import ContainerPersistence
import ContainerizationOCI
import Foundation

extension Gateway {
    /// `docker save`: resolve every selector to exact native store references
    /// before any native work, then stage Apple's OCI-layout tar privately so
    /// native failures surface before the 200 response. Apple saves an OCI
    /// layout, not Docker's legacy archive format. The shared store is only
    /// read; nothing is pulled implicitly.
    func saveImages(_ request: Request, name: String?) async throws -> Response {
        let names = try imageSaveNames(request, name: name)
        let references = try await saveImageReferences(names)
        let workspace = try ArchiveWorkspace(parent: store.directory)
        let archive = workspace.directory + "/images.tar"
        let runtime = runtime
        try await withTimeout(.seconds(300)) { try await runtime.saveImages(references, to: archive) }
        let reader = try FileHandle(forReadingFrom: URL(fileURLWithPath: archive))
        for reference in references { emit("image", "save", reference) }
        return Response(contentType: "application/x-tar") { output in
            // Capturing both owners also covers responses whose stream never starts.
            defer {
                withExtendedLifetime(workspace) {}
                try? reader.close()
            }
            try await pump(reader) { try await output.write($0) }
        }
    }

    /// Stable, deduplicated native store references for Docker save selectors:
    /// image IDs and digests resolve through the existing image lookup, and a
    /// bare repository selects every local reference of that repository.
    func saveImageReferences(_ names: [String]) async throws -> [String] {
        for name in names { try checkSaveName(name) }
        let images = try await runtime.images()
        var references: [String] = []
        var seen = Set<String>()
        for name in names {
            let resolved = try await imageReference(name)
            let matches: [String]
            if isDigestOnlyImageReference(resolved) {
                // Apple's dangling store keys are digest strings, not names.
                matches = images.map(imageStoreReference).contains(resolved) ? [resolved] : []
            } else {
                let normalized = try runtime.normalizeImageReference(resolved)
                matches = try imageSaveMatches(resolved, normalized: normalized, images: images)
            }
            guard !matches.isEmpty else { throw missing("image", name) }
            for match in matches where seen.insert(match).inserted { references.append(match) }
        }
        return references
    }
}

/// Bulk saves repeat `names`; every other query option is a singleton that
/// Docker API 1.41–1.45 does not define for image save.
func imageSaveNames(_ request: Request, name: String?) throws -> [String] {
    guard request.body.isEmpty else { throw invalid("image save does not accept a request body") }
    if let name {
        for key in request.query.keys { throw unsupported("image save option \(key)") }
        guard !name.isEmpty else { throw invalid("image save requires an image name") }
        return [name]
    }
    for (key, values) in request.query {
        guard key == "names" else {
            guard values.count == 1 else { throw invalid("image save accepts one \(key) value") }
            throw unsupported(
                key == "platform" ? "image save platform selection (Docker API 1.48)" : "image save option \(key)")
        }
    }
    let names = request.query["names"] ?? []
    guard !names.isEmpty, names.allSatisfy({ !$0.isEmpty }) else {
        throw invalid("image save requires at least one nonempty image name")
    }
    return names
}

/// Exact native store references selected by one resolved save name. A bare
/// repository selects every local reference of that repository, like Docker's
/// reference-store lookup; other spellings match an exact canonical store
/// reference. A repository-qualified digest must exist under that reference;
/// it must not export unrelated repository tags that share the same digest.
func imageSaveMatches(_ name: String, normalized: String, images: [JSON]) throws -> [String] {
    var entries: [(key: String, canonical: String)] = []
    for image in images {
        let key = imageStoreReference(image)
        guard !key.isEmpty else { continue }
        entries.append((key, try canonicalImageReference(key)))
    }
    let parsed = try Reference.parse(name)
    if parsed.tag == nil, parsed.digest == nil {
        // Docker aliases normalize before the repository comparison, so
        // "alpine" never prefix-matches "alpine2" or "alpine-extra".
        let repository = try Reference.parse(normalized).name
        return
            entries
            .filter { !isDigestOnlyImageReference($0.key) }
            .filter { (try? Reference.parse($0.canonical).name) == repository }
            .map(\.key)
            .sorted()
    }
    return entries.filter { $0.canonical == normalized }.map(\.key).sorted()
}

/// Fully qualified spelling of a Docker reference, mirroring Apple's
/// ClientImage.normalizeReference: native Reference parsing plus the default
/// registry domain, the "library" repository and the "latest" tag. Digest-only
/// store keys are not named references and return unchanged.
func canonicalImageReference(_ reference: String) throws -> String {
    if isDigestOnlyImageReference(reference) { return reference }
    do {
        let parsed = try Reference.parse(reference)
        let qualified = parsed.domain == nil ? RegistryConfig.defaultDomain + "/" + reference : reference
        let normalized = try Reference.parse(qualified)
        normalized.normalize()
        return normalized.description
    } catch {
        throw invalid("invalid image reference \(reference)")
    }
}

/// Apple's dangling store keys and content digests are digest strings.
func isDigestOnlyImageReference(_ reference: String) -> Bool {
    let hex = reference.hasPrefix("sha256:") ? String(reference.dropFirst(7)) : reference
    return hex.count == 64 && hex.allSatisfy { "0123456789abcdef".contains($0) }
}

/// Docker's reference grammar, anchored full-string. Reference.parse matches
/// prefixes, so without this an unvalidated spelling like "alpine::3.22"
/// would parse as a bare repository and select every alpine tag.
private let imageNamePattern =
    #"^(?:(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]*[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]*[a-zA-Z0-9])?)*|\[[a-fA-F0-9:]+\])(?::[0-9]+)?/)?"#
    + #"[a-z0-9]+(?:(?:[._]|__|-+)[a-z0-9]+)*(?:/[a-z0-9]+(?:(?:[._]|__|-+)[a-z0-9]+)*)*"#
    + #"(?::[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127})?(?:@sha256:[0-9a-fA-F]{64})?$"#

func checkSaveName(_ name: String) throws {
    try checkReference(name)
    guard name.utf8.count <= 512 else { throw invalid("image save reference exceeds 512 bytes") }
    guard isDigestOnlyImageReference(name) || name.range(of: imageNamePattern, options: .regularExpression) != nil
    else { throw invalid("invalid image reference \(name)") }
}

import Darwin
import Foundation

/// Empty/inactive sets do not constrain image lists; active values must agree.
private func imageListDangling(_ values: [String]?) throws -> Bool? {
    guard let values, !values.isEmpty else { return nil }
    var result: Bool?
    for value in values {
        let parsed: Bool
        switch value {
        case "1", "true": parsed = true
        case "0", "false": parsed = false
        default: throw invalid("invalid dangling filter")
        }
        if let result, result != parsed { throw invalid("contradictory dangling filter") }
        result = parsed
    }
    return result
}

/// Descriptor identity is independent of the number of native store references.
func imageIdentity(_ image: JSON) throws -> String {
    guard case .string(let id) = image["configuration"]["descriptor"]["digest"], !id.isEmpty else {
        throw APIError(502, "native image has no valid image ID")
    }
    return id
}

func imageIdentityGroups(_ images: [JSON]) throws -> [String: [JSON]] {
    var groups: [String: [JSON]] = [:]
    for image in images {
        groups[try imageIdentity(image), default: []].append(image)
    }
    return groups
}

/// Project references before classifying dangling images, as image listing requires.
func imageGroupReferences(_ images: [JSON], matching patterns: [String] = []) -> (tags: [String], digests: [String]) {
    var tags = Set<String>()
    var digests = Set<String>()
    for image in images {
        let name = image["configuration"]["name"].string
        if !patterns.isEmpty {
            let key = imageStoreReference(image)
            let familiar = familiarImageName(key)
            let candidates = [name, key, familiar, imageRepository(familiar)]
            guard patterns.contains(where: { pattern in candidates.contains { fnmatch(pattern, $0, 0) == 0 } })
            else { continue }
        }
        let refs = imageRepoReferences(name)
        tags.formUnion(refs.tags.strings)
        digests.formUnion(refs.digests.strings)
    }
    return (tags.sorted(), digests.sorted())
}

func imageIDPrefix(_ reference: String) -> String? {
    let digest = reference.hasPrefix("sha256:") ? String(reference.dropFirst(7)) : reference
    guard (12...64).contains(digest.count), digest.allSatisfy({ "0123456789abcdef".contains($0) }) else {
        return nil
    }
    return "sha256:" + digest
}

extension Gateway {
    func listImages(_ request: Request) async throws -> Response {
        let filters: [String: [String]]
        do {
            filters = try request.filters(["reference", "label", "dangling", "before", "since", "until"])
        } catch is DecodingError {
            throw invalid("invalid filters JSON")
        }
        let dangling = try imageListDangling(filters["dangling"])
        let references = filters["reference"] ?? []
        let times = try ImageListTimeOptions(filters: filters, normalize: runtime.normalizeImageReference)
        let images = try await runtime.images()
        let groups = try imageIdentityGroups(images)
        let window = try times.resolve(groups)
        var summaries: [JSON] = []
        for group in groups.values {
            // Keep metadata independent of reference projection and native list order.
            guard let representative = group.min(by: { imageStoreReference($0) < imageStoreReference($1) }) else {
                continue
            }
            guard
                matchesLabels(
                    (storedImageVariant(representative) ?? .null)["config"]["config"]["Labels"], filters["label"]
                )
            else { continue }
            let (tags, digests) = imageGroupReferences(group, matching: references)
            // Reference filtering projects named references before dangling classification.
            if !references.isEmpty && tags.isEmpty && digests.isEmpty { continue }
            if let dangling {
                if dangling && !tags.isEmpty { continue }
                if !dangling && tags.isEmpty && digests.isEmpty { continue }
            }
            guard try window.matches(group) else { continue }
            var summary = imageSummary(representative)
            summary["RepoTags"] = .strings(tags)
            summary["RepoDigests"] = .strings(digests)
            summaries.append(summary)
        }
        summaries.sort {
            let left = $0["Created"].int
            let right = $1["Created"].int
            return left == right ? $0["Id"].string < $1["Id"].string : left > right
        }
        return try Response(json: .array(summaries))
    }
    func imageReference(_ reference: String) async throws -> String {
        try checkReference(reference)
        if let prefix = imageIDPrefix(reference) {
            let images = try await runtime.images().filter {
                $0["configuration"]["descriptor"]["digest"].string.hasPrefix(prefix)
            }
            let digests = Set(images.map { $0["configuration"]["descriptor"]["digest"].string })
            if digests.count > 1 { throw conflict("ambiguous image ID") }
            guard let image = images.first else { throw missing("image", reference) }
            return image["configuration"]["name"].string
        }
        return reference
    }
    func inspectImage(_ request: Request, name: String) async throws -> Response {
        try checkReference(name)
        let snapshot: [String: [JSON]]
        let image: JSON
        let id: String
        var inspect: JSON
        if let prefix = imageIDPrefix(name) {
            // Resolve and project from one snapshot, not one lookup per alias.
            snapshot = try imageIdentityGroups(await runtime.images())
            let matches = snapshot.keys.filter { $0.hasPrefix(prefix) }
            if matches.count > 1 { throw conflict("ambiguous image ID") }
            guard let resolvedID = matches.first,
                let representative = snapshot[resolvedID]?.min(by: { imageStoreReference($0) < imageStoreReference($1) }
                )
            else { throw missing("image", name) }
            image = try await runtime.image(imageStoreReference(representative))
            id = try imageIdentity(image)
            // A tag can move between snapshot and lookup; never substitute its new image.
            guard id == resolvedID else { throw conflict("image reference changed during ID lookup") }
            inspect = try await inspectImageVariant(image, request: request)
        } else {
            image = try await runtime.image(name)
            // Reject malformed identity before interpreting platform availability.
            id = try imageIdentity(image)
            inspect = try await inspectImageVariant(image, request: request)
            snapshot = try imageIdentityGroups(await runtime.images())
        }
        let references = snapshot[id] ?? []
        let refs = imageGroupReferences(references)
        inspect["RepoTags"] = .strings(refs.tags)
        inspect["RepoDigests"] = .strings(refs.digests)
        if let lastTagTime = lastImageTagTime(references, digest: id) {
            inspect["Metadata"] = ["LastTagTime": .string(lastTagTime)]
        }
        return try Response(json: inspect)
    }

    private func inspectImageVariant(_ image: JSON, request: Request) async throws -> JSON {
        let platform = request.value("platform")
        var inspect = try imageInspect(image, platform: platform)
        if request.flag("dockairManifest"), let variant = imageVariant(image, platform: platform),
            let expected = variant["digest"].optionalString,
            let child = try? await runnableImageManifest(
                root: image["configuration"]["descriptor"], platform: variant["platform"], runtime: runtime),
            child["digest"].string == expected
        {
            inspect["ImageManifestDescriptor"] = child
        }
        try Task.checkCancellation()
        return inspect
    }

    func pullImage(_ request: Request) throws -> Response {
        let credentials = try DockerRegistryCredentials.header(request)
        var ref = request.value("fromImage")
        let tag = request.value("tag")
        if !tag.isEmpty { ref += (tag.hasPrefix("sha256:") ? "@" : ":") + tag }
        try checkReference(ref)
        _ = try nativePlatform(request.value("platform"))
        let reference = ref
        let runtime = runtime
        _ = try credentials?.matching(runtime.normalizeImageReference(reference))
        return Response(contentType: "application/json") { output in
            do {
                try await output.json(["status": .string("Pulling \(reference) with Apple Container")])
                let before = (try? await runtime.image(reference))?["configuration"]["descriptor"]["digest"].string
                let snapshot = try await self.transferImage(
                    reference, platform: request.value("platform"), credentials: credentials
                ) { progress in try? await output.json(progress.docker) }
                try await output.json(["id": "image", "status": "Pull complete"])
                // Moby's final line (daemon/containerd/image_pull.go compares the digests too);
                // docker-java's pull callback requires one of these two.
                let after = snapshot?["configuration"]["descriptor"]["digest"].string
                let newer = before == nil || before != after
                let name = familiarImageName((try? canonicalImageReference(reference)) ?? reference)
                try await output.json([
                    "status": .string(
                        "Status: " + (newer ? "Downloaded newer image" : "Image is up to date") + " for \(name)")
                ])
            } catch {
                let message =
                    credentials == nil ? String(describing: error) : DockerRegistryCredentials.transferError(error)
                try? await output.json([
                    "error": .string(message), "errorDetail": ["message": .string(message)],
                ])
            }
        }
    }
    /// Pulls with the client's login, or through Apple's image service and its own logins. Returns
    /// the image that `reference` names afterwards.
    func transferImage(
        _ reference: String, platform requested: String, credentials: DockerRegistryCredentials?,
        stallLimit: Duration = pullStallLimit, progress: @escaping @Sendable (ImagePullProgress) async -> Void
    ) async throws -> JSON? {
        var platform = requested
        let pulled: LoadedImage?
        if let credentials {
            let name = try credentials.matching(runtime.normalizeImageReference(reference))
            (platform, pulled) = try await credentials.pull(
                name, platform: platform, parent: store.directory, runtime: runtime, stallLimit: stallLimit,
                progress: progress)
        } else {
            if platform.isEmpty {
                // Apple's request for the platforms has no timeout either.
                let runtime = runtime
                let offered = try await withProgressDeadline(
                    idle: stallLimit, stalled: PullStalled(reference: reference)
                ) { _ in try await runtime.imagePlatforms(reference) }
                platform = try defaultPullPlatform(offered)
            }
            pulled = try await runtime.pullWithIdentity(reference, platform: platform, progress: progress)
        }
        let snapshot = try? await runtime.image(reference)
        if let pulled, pulled.descriptor?["digest"] == snapshot?["configuration"]["descriptor"]["digest"] {
            try recordImageUpdates([pulled])
        }
        emitImageTransfer("pull", reference: reference, snapshot: snapshot, platform: platform)
        return snapshot
    }
    func imageRoute(_ request: Request, tail: String) async throws -> Response {
        var tail = tail
        var action = ""
        for suffix in ["/json", "/tag", "/push", "/get", "/history"] where tail.hasSuffix(suffix) {
            tail = String(tail.dropLast(suffix.count))
            action = String(suffix.dropFirst())
            break
        }
        if action == "get" {
            guard request.method == "GET" else { throw unsupported("image operation \(request.method) get") }
            // Validate the query before resolving the name to native work.
            return try await saveImages(request, name: tail)
        }
        if action == "history" {
            guard request.method == "GET" else { throw unsupported("image operation \(request.method) history") }
            return try await imageHistory(request, name: tail)
        }
        if request.method == "GET", action == "json" {
            return try await inspectImage(request, name: tail)
        }
        if request.method == "DELETE", action.isEmpty { return try await removeImage(request, name: tail) }
        let ref = try await imageReference(tail)
        switch request.method + " " + action {
        case "POST tag":
            let target = request.value("repo") + ":" + (request.value("tag").isEmpty ? "latest" : request.value("tag"))
            try checkReference(request.value("repo"))
            try checkReference(target)
            if let id = try await runtime.tagWithIdentity(ref, target: target), !id.isEmpty {
                let snapshot = try? await runtime.image(target)
                let same = snapshot?["configuration"]["descriptor"]["digest"].string == id
                if same {
                    try recordImageUpdates([LoadedImage(reference: target, descriptor: ["digest": .string(id)])])
                }
                let name = imageEventReference(target).full
                emit("image", "tag", id, labels: imageEventAttributes(same ? snapshot : nil, name: name))
            }
            return Response(201)
        case "POST push":
            let credentials = try DockerRegistryCredentials.header(request)
            let tag = request.value("tag")
            let reference = tag.isEmpty ? ref : imageRepository(ref) + ":" + tag
            let runtime = runtime
            try checkReference(reference)
            let authenticatedName = try credentials?.matching(runtime.normalizeImageReference(reference))
            let parent = store.directory
            return Response(contentType: "application/json") { output in
                do {
                    try await output.json(["status": .string("Pushing \(reference)")])
                    if let credentials, let authenticatedName {
                        let platforms: [String]
                        if let token = credentials.token {
                            let client = try await token.client(
                                authenticatedName, actions: "pull,push", workspace: ArchiveWorkspace(parent: parent))
                            platforms = try await runtime.push(authenticatedName, client: client)
                        } else {
                            platforms = try await runtime.push(authenticatedName, auth: credentials.authentication)
                        }
                        if !platforms.isEmpty {
                            try await output.json([
                                "status": .string("Pushed available platforms: " + platforms.joined(separator: ", "))
                            ])
                        }
                    } else {
                        try await runtime.push(reference)
                    }
                    let snapshot = try? await runtime.image(reference)
                    await self.emitImageTransfer("push", reference: reference, snapshot: snapshot)
                    try await output.json(["status": .string("Pushed \(reference)")])
                } catch {
                    let message =
                        (error as? RegistryPushRefusal)?.rawValue
                        ?? (credentials == nil
                            ? String(describing: error) : DockerRegistryCredentials.transferError(error))
                    try? await output.json([
                        "error": .string(message), "errorDetail": ["message": .string(message)],
                    ])
                }
            }
        default: throw unsupported("image operation \(request.method) \(action)")
        }
    }
}

/// Moby pulls only the host platform when none is requested (`filterManifests`
/// with linux/arm64/v8), while Apple's default pulls every listed variant,
/// Windows images included. linux/amd64 is the fallback, because DockAir runs it
/// under Rosetta; Moby refuses an index without an arm64 entry. An image that
/// lists no platforms keeps Apple's default.
func defaultPullPlatform(_ available: [String]) throws -> String {
    if available.isEmpty { return "" }
    if available.contains(where: { $0 == "linux/arm64" || $0 == "linux/arm64/v8" }) { return "linux/arm64" }
    if available.contains("linux/amd64") { return "linux/amd64" }
    throw APIError(404, "no matching manifest for linux/arm64/v8 in the manifest list entries")
}

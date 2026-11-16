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
        guard patterns.isEmpty || patterns.contains(where: { fnmatch($0, name, 0) == 0 }) else { continue }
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
            filters = try request.filters(["reference", "label", "dangling"])
        } catch is DecodingError {
            throw invalid("invalid filters JSON")
        }
        let dangling = try imageListDangling(filters["dangling"])
        let references = filters["reference"] ?? []
        let images = try await runtime.images()
        let groups = try imageIdentityGroups(images)
        var summaries: [JSON] = []
        for group in groups.values {
            // Keep metadata independent of reference projection and native list order.
            guard let representative = group.min(by: { imageStoreReference($0) < imageStoreReference($1) }) else {
                continue
            }
            guard
                matchesLabels(
                    (imageVariant(representative) ?? .null)["config"]["config"]["Labels"], filters["label"]
                )
            else { continue }
            let (tags, digests) = imageGroupReferences(group, matching: references)
            // Reference filtering projects named references before dangling classification.
            if !references.isEmpty && tags.isEmpty && digests.isEmpty { continue }
            if let dangling {
                if dangling && !tags.isEmpty { continue }
                if !dangling && tags.isEmpty && digests.isEmpty { continue }
            }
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
        } else {
            image = try await runtime.image(name)
            // Reject malformed identity before interpreting platform availability.
            id = try imageIdentity(image)
            var inspect = try imageInspect(image, platform: request.value("platform"))
            snapshot = try imageIdentityGroups(await runtime.images())
            let refs = imageGroupReferences(snapshot[id] ?? [])
            inspect["RepoTags"] = .strings(refs.tags)
            inspect["RepoDigests"] = .strings(refs.digests)
            return try Response(json: inspect)
        }
        var inspect = try imageInspect(image, platform: request.value("platform"))
        let refs = imageGroupReferences(snapshot[id] ?? [])
        inspect["RepoTags"] = .strings(refs.tags)
        inspect["RepoDigests"] = .strings(refs.digests)
        return try Response(json: inspect)
    }

    func pullImage(_ request: Request) throws -> Response {
        try checkRegistryAuth(request)
        var ref = request.value("fromImage")
        let tag = request.value("tag")
        if !tag.isEmpty { ref += (tag.hasPrefix("sha256:") ? "@" : ":") + tag }
        try checkReference(ref)
        _ = try nativePlatform(request.value("platform"))
        let reference = ref
        let runtime = runtime
        return Response(contentType: "application/json") { output in
            do {
                try await output.json(["status": .string("Pulling \(reference) with Apple Container")])
                var platform = request.value("platform")
                if platform.isEmpty { platform = try defaultPullPlatform(try await runtime.imagePlatforms(reference)) }
                func digest() async -> String? {
                    (try? await runtime.image(reference))?["configuration"]["descriptor"]["digest"].string
                }
                let before = await digest()
                try await runtime.pull(reference, platform: platform) { progress in
                    try? await output.json(progress.docker)
                }
                await self.emit("image", "pull", reference)
                try await output.json(["id": "image", "status": "Pull complete"])
                // Moby's final line (daemon/containerd/image_pull.go compares the digests too);
                // docker-java's pull callback requires one of these two.
                let after = await digest()
                let newer = before == nil || before != after
                let name = familiarImageName((try? canonicalImageReference(reference)) ?? reference)
                try await output.json([
                    "status": .string(
                        "Status: " + (newer ? "Downloaded newer image" : "Image is up to date") + " for \(name)")
                ])
            } catch {
                try? await output.json([
                    "error": .string(String(describing: error)),
                    "errorDetail": ["message": .string(String(describing: error))],
                ])
            }
        }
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
        let ref = try await imageReference(tail)
        switch request.method + " " + action {
        case "POST tag":
            let target = request.value("repo") + ":" + (request.value("tag").isEmpty ? "latest" : request.value("tag"))
            try checkReference(request.value("repo"))
            try checkReference(target)
            try await runtime.tag(ref, target: target)
            emit("image", "tag", target)
            return Response(201)
        case "DELETE ":
            // Match Docker's in-use protection even though the native image API deletes by reference.
            let image = try await runtime.image(ref)
            let digest = image["configuration"]["descriptor"]["digest"].string
            if !request.flag("force"),
                try await runtime.containers().contains(where: {
                    $0["configuration"]["image"]["descriptor"]["digest"].string == digest
                })
            {
                throw conflict("image is in use by a container; use --force to remove its reference")
            }
            try await runtime.deleteImage(ref)
            emit("image", "delete", ref)
            return try Response(json: [["Untagged": .string(ref)]])
        case "POST push":
            try checkRegistryAuth(request)
            let tag = request.value("tag")
            let reference = tag.isEmpty ? ref : imageRepository(ref) + ":" + tag
            let runtime = runtime
            try checkReference(reference)
            return Response(contentType: "application/json") { output in
                do {
                    try await output.json(["status": .string("Pushing \(reference)")])
                    try await runtime.push(reference)
                    await self.emit("image", "push", reference)
                    try await output.json(["status": .string("Pushed \(reference)")])
                } catch {
                    try? await output.json([
                        "error": .string(String(describing: error)),
                        "errorDetail": ["message": .string(String(describing: error))],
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

import Foundation

/// Apple's runtime images, protected under any tag: the stock init image may
/// differ from DockAir's configured one when Apple's CLI shares the store.
let infrastructureImageRepositories: Set<String> = [
    "ghcr.io/apple/containerization/vminit", "ghcr.io/apple/container-builder-shim/builder",
]

extension Gateway {
    /// Removes unused images from Apple's shared store, then collects orphaned
    /// content. Like the other prunes, this is sequential, not transactional.
    func pruneImages(_ request: Request) async throws -> Response {
        guard request.body.isEmpty, request.query.keys.allSatisfy({ $0 == "filters" }),
            (request.query["filters"]?.count ?? 0) <= 1
        else { throw invalid("image prune accepts one filters query and no body") }
        let filters: [String: [String]]
        do { filters = try request.filters(["dangling", "label", "label!", "until"]) } catch let error as APIError {
            throw error
        } catch { throw invalid("invalid image prune filters JSON") }
        try checkPruneLabels(filters)
        let danglingOnly = try pruneDangling(filters["dangling"])
        let cutoff = try pruneUntil(filters["until"])

        let infrastructure = try await runtime.infrastructureImages()
        // Every native container counts, including Apple CLI containers,
        // DockAir helpers and the builder, whether running or stopped.
        let natives = try await runtime.containers()
        let usedDigests = Set(natives.map { $0["configuration"]["image"]["descriptor"]["digest"].string })
        let usedReferences = Set(natives.map { $0["configuration"]["image"]["reference"].string })
        let groups = Dictionary(grouping: try await runtime.images()) {
            $0["configuration"]["descriptor"]["digest"].string
        }

        var deleted: [JSON] = []
        var untagged = 0
        do {
            for (digest, images) in groups.sorted(by: { $0.key < $1.key }) where !digest.isEmpty {
                try Task.checkCancellation()
                guard !closing else { throw APIError(503, "gateway is closing") }
                let references = images.map(imageStoreReference).sorted()
                guard !usedDigests.contains(digest),
                    references.allSatisfy({
                        !usedReferences.contains($0) && !infrastructure.contains($0)
                            && !infrastructureImageRepositories.contains(imageRepository($0))
                    }),
                    !danglingOnly || images.allSatisfy(imageIsDangling)
                else { continue }
                // References sharing a digest share the index and its config.
                let config = (storedImageVariant(images[0]) ?? .null)["config"]
                if let cutoff {
                    guard let created = pruneCreationTime(config["created"].string), created <= cutoff else {
                        continue
                    }
                }
                guard pruneMatchesLabels(config["config"]["Labels"], filters) else { continue }
                for reference in references {
                    try await runtime.untagImage(reference)
                    try forgetImageUpdate(reference: reference, digest: digest)
                    untagged += 1
                    emit("image", "untag", digest, labels: ["name": .string(reference)])
                    deleted.append(["Untagged": .string(familiarImageName(reference))])
                }
                emit("image", "delete", digest)
                deleted.append(["Deleted": .string(digest)])
            }
        } catch {
            // Earlier untags have committed; reclaim their content anyway.
            _ = try? await runtime.collectImageGarbage()
            let failure = runtimeError(error)
            throw APIError(
                failure.status, "image prune stopped after \(untagged) completed untags: \(failure.message)")
        }
        // Collection is store-wide, so it also reclaims content orphaned by
        // earlier `docker rmi` calls, which untag without collecting.
        let reclaimed = try await runtime.collectImageGarbage()
        emitPruneCompletion("image", reclaimed: reclaimed)
        return try Response(json: ["ImagesDeleted": .array(deleted), "SpaceReclaimed": .integer(reclaimed)])
    }
}

/// Native list entries carry the exact store key as `buildReference`.
func imageStoreReference(_ image: JSON) -> String {
    let reference = image["buildReference"].string
    return reference.isEmpty ? image["configuration"]["name"].string : reference
}

/// Moby's `GetBoolOrDefault("dangling", true)`: only these exact spellings,
/// no empty group, and no group holding both true and false values.
func pruneDangling(_ values: [String]?) throws -> Bool {
    guard let values else { return true }
    let isTrue = values.contains("1") || values.contains("true")
    let isFalse = values.contains("0") || values.contains("false")
    guard isTrue != isFalse else { throw invalid("invalid filter 'dangling=\(values.joined(separator: ","))'") }
    return isTrue
}

import Foundation

/// `DELETE /images/{name}` (`docker rmi`), following Moby v26.1.0's `ImageService.ImageDelete`
/// (daemon/images/image_delete.go). A name removes that reference, and the image only with its
/// last one. An ID removes every reference, which needs `force` when they span repositories.
extension Gateway {
    func removeImage(_ request: Request, name: String) async throws -> Response {
        try checkReference(name)
        let force = request.flag("force")
        let images = try await runtime.images()
        let groups = Dictionary(grouping: images) { $0["configuration"]["descriptor"]["digest"].string }
        let digest: String
        var target: String?
        if let prefix = imageIDPrefix(name) {
            let matches = groups.keys.filter { !$0.isEmpty && $0.hasPrefix(prefix) }
            if matches.count > 1 { throw conflict("ambiguous image ID") }
            guard let match = matches.first else { throw missing("image", name) }
            digest = match
        } else {
            let reference = try runtime.normalizeImageReference(name)
            guard let image = images.first(where: { imageStoreReference($0) == reference }) else {
                throw missing("image", name)
            }
            digest = image["configuration"]["descriptor"]["digest"].string
            target = reference
        }
        let group = groups[digest] ?? []
        // An untagged import keeps an internal store name that Docker clients never see;
        // digest references (`repo@sha256:…`) are names, as in Moby.
        let references = group.map(imageStoreReference).sorted()
        let hidden = references.filter(isInternalImageName)
        let named = references.filter { !isInternalImageName($0) }
        let users = try await runtime.containers().filter {
            $0["configuration"]["image"]["descriptor"]["digest"].string == digest
        }
        let running = users.first { containerState($0) == "running" }
        let stopped = users.first { containerState($0) != "running" }
        let shortID = String(digest.split(separator: ":").last?.prefix(12) ?? "")
        func deleteConflict(cannotBeForced: Bool, _ message: String) -> APIError {
            let forcing = cannotBeForced ? "cannot be forced" : "must be forced"
            return conflict("conflict: unable to delete \(shortID) (\(forcing)) - \(message)")
        }
        var records: [JSON] = []
        func untag(_ reference: String) async throws -> JSON {
            try await runtime.untagImage(reference)
            try forgetImageUpdate(reference: reference, digest: digest)
            emit("image", "untag", digest, labels: ["name": .string(reference)])
            return ["Untagged": .string(familiarImageName(reference))]
        }
        if let target {
            if !force, isSingleReference(named), let user = users.first {
                throw conflict(
                    "conflict: unable to remove repository reference \"\(name)\" (must force) - container "
                        + "\(containerShortID(user)) is using its referenced image \(shortID)")
            }
            records.append(try await untag(target))
            var remaining = named.filter { $0 != target }
            // Removing a repository's last tag also removes its digest references.
            let repository = imageRepository(target)
            if !target.contains("@"),
                !remaining.contains(where: { !$0.contains("@") && imageRepository($0) == repository })
            {
                for reference in remaining where reference.contains("@") && imageRepository(reference) == repository {
                    records.append(try await untag(reference))
                }
                remaining.removeAll { $0.contains("@") && imageRepository($0) == repository }
            }
            guard remaining.isEmpty else { return try Response(json: .array(records)) }
            // Moby keeps an image a container still uses, without reporting a deletion.
            if running != nil || (!force && stopped != nil) { return try Response(json: .array(records)) }
        } else {
            if let running {
                throw deleteConflict(
                    cannotBeForced: true, "image is being used by running container \(containerShortID(running))")
            }
            if !force, !named.isEmpty, !isSingleReference(named) {
                throw deleteConflict(cannotBeForced: false, "image is referenced in multiple repositories")
            }
            if !force, let stopped {
                throw deleteConflict(
                    cannotBeForced: false, "image is being used by stopped container \(containerShortID(stopped))")
            }
            for reference in named { records.append(try await untag(reference)) }
        }
        for reference in hidden { _ = try await untag(reference) }
        emit("image", "delete", digest)
        records.append(["Deleted": .string(digest)])
        return try Response(json: .array(records))
    }
}

/// DockAir's store names for images without a Docker name: untagged imports and commits.
func isInternalImageName(_ reference: String) -> Bool {
    reference.isEmpty || reference.hasPrefix("sha256:") || reference.contains("<none>")
        || imageRepository(reference) == untaggedCommitRepository
}

/// Moby's `isSingleReference`: at most one tag, and every reference in that tag's repository
/// (or, with only digest references, in one repository).
func isSingleReference(_ references: [String]) -> Bool {
    guard references.count > 1 else { return references.count == 1 }
    let tags = references.filter { !$0.contains("@") }
    guard tags.count <= 1 else { return false }
    let repositories = Set(references.filter { $0.contains("@") }.map(imageRepository))
    return repositories.count == 1 && repositories.contains(imageRepository(tags.first ?? references[0]))
}

/// The Docker ID of a native container DockAir owns, else Apple's ID, shortened as Moby does.
func containerShortID(_ native: JSON) -> String {
    let owner = native["configuration"]["labels"]["io.dockair.id"].string
    return String((owner.isEmpty ? native["id"].string : owner).prefix(12))
}

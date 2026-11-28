import Foundation

/// Keep the suffix actually supplied (including a digest). Parsing a bare
/// repository must not invent a `:latest` tag for a transfer event.
func imageEventReference(_ reference: String) -> (full: String, repository: String) {
    let rawRepository = imageRepository(reference)
    guard let familiar = eventFamiliarRepository(reference) else { return (reference, rawRepository) }
    return (familiar + reference.dropFirst(rawRepository.count), familiar)
}

func imageEventAttributes(_ snapshot: JSON?, name: String, platform: String = "") -> JSON {
    var labels = snapshot.flatMap { storedImageVariant($0, platform: platform) }?["config"]["config"]["Labels"] ?? [:]
    labels["name"] = .string(name)
    return labels
}

extension Gateway {
    func emitImageTransfer(_ action: String, reference: String, snapshot: JSON?, platform: String = "") {
        let (full, repository) = imageEventReference(reference)
        emit("image", action, full, labels: imageEventAttributes(snapshot, name: repository, platform: platform))
    }
}

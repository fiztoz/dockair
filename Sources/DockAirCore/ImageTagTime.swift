import Foundation

struct ImageTagTime: Codable, Sendable {
    let digest: String
    let date: Date
}

extension Gateway {
    /// Use only descriptors returned by the successful operation. An image lookup
    /// performed afterwards can already refer to somebody else's replacement tag.
    func recordImageUpdates(_ images: [LoadedImage], now: Date = Date()) throws {
        var updates: [String: ImageTagTime] = [:]
        for image in images {
            guard let digest = image.descriptor?["digest"].optionalString, !digest.isEmpty else { continue }
            let name = (try? runtime.normalizeImageReference(image.reference)) ?? image.reference
            updates[name] = ImageTagTime(digest: digest, date: now)
        }
        if !updates.isEmpty {
            try store.update { $0.imageTagTimes.merge(updates) { _, new in new } }
        }
    }

    func forgetImageUpdate(reference: String, digest: String) throws {
        let name = (try? runtime.normalizeImageReference(reference)) ?? reference
        if store.snapshot().imageTagTimes[name]?.digest == digest {
            try store.update { $0.imageTagTimes.removeValue(forKey: name) }
        }
    }

    /// Moby uses the newest update of the references that currently share the
    /// image's root digest. Freshness must never follow a tag to another root.
    func lastImageTagTime(_ references: [JSON], digest: String) -> String? {
        let times = store.snapshot().imageTagTimes
        let dates = references.compactMap { image -> Date? in
            let reference = imageStoreReference(image)
            let name = (try? runtime.normalizeImageReference(reference)) ?? reference
            guard let record = times[name], record.digest == digest else { return nil }
            return record.date
        }
        return dates.max()?.ISO8601Format(.init(includingFractionalSeconds: true))
    }
}

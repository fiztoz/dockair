import Foundation

extension Gateway {
    /// Read-only Docker history backed by OCI config history. Apple exposes
    /// manifest blob sizes, not Moby's per-layer filesystem/snapshot usage.
    func imageHistory(_ request: Request, name: String) async throws -> Response {
        guard request.body.isEmpty else { throw invalid("image history does not accept a request body") }
        for (key, values) in request.query {
            guard values.count == 1 else { throw invalid("image history accepts one \(key) value") }
            if key == "platform" { throw unsupported("image history platform selection (Docker API 1.48)") }
            throw invalid("unknown image history option \(key)")
        }
        let reference = try await imageReference(name)
        let image = try await runtime.image(reference)
        var rows = try imageHistoryRows(image)
        if !rows.isEmpty {
            let id = image["configuration"]["descriptor"]["digest"].string
            guard !id.isEmpty else { throw APIError(502, "image history has no image ID") }
            let images = try await runtime.images()
            var tags = Set(imageRepoReferences(image["configuration"]["name"].string).tags.strings)
            for candidate in images {
                let configuration = candidate["configuration"]
                guard configuration["descriptor"]["digest"].string == id else { continue }
                tags.formUnion(imageRepoReferences(configuration["name"].string).tags.strings)
            }
            rows[0]["Id"] = .string(id)
            rows[0]["Tags"] = tags.isEmpty ? .null : .strings(tags.sorted())
        }
        return try Response(json: .array(rows))
    }
}

/// OCI history is oldest-first and metadata-only entries consume no layers.
/// Report one row per recorded entry, never invent missing build steps or
/// ancestry. Missing timestamps follow Docker's Unix-zero convention.
func imageHistoryRows(_ image: JSON) throws -> [JSON] {
    guard let variant = storedImageVariant(image) else { throw missing("image platform", storedImagePlatforms) }
    let value = variant["config"]["history"]
    if value == .null { return [] }
    guard case .array(let history) = value else { throw APIError(502, "invalid OCI image history") }
    let layers = variant["layers"].array
    var layerIndex = 0
    var rows: [JSON] = []
    for entry in history {
        guard case .object = entry else { throw APIError(502, "invalid OCI history entry") }
        let empty = entry["empty_layer"]
        guard empty == .null || empty == .bool(true) || empty == .bool(false) else {
            throw APIError(502, "invalid OCI history empty_layer")
        }
        let createdBy = try historyString(entry["created_by"], field: "created_by")
        let comment = try historyString(entry["comment"], field: "comment")
        let createdString = try historyString(entry["created"], field: "created")
        var created: Int64 = 0
        if !createdString.isEmpty {
            guard let date = parsedDate(createdString) else { throw APIError(502, "invalid OCI history created date") }
            created = Int64(date.timeIntervalSince1970.rounded(.down))
        }
        var size: Int64 = 0
        if !empty.bool {
            guard layerIndex < layers.count else {
                throw APIError(502, "OCI history has more nonempty entries than layers")
            }
            guard case .integer(let bytes) = layers[layerIndex]["size"], bytes >= 0 else {
                throw APIError(502, "invalid OCI history layer size")
            }
            size = bytes
            layerIndex += 1
        }
        rows.append([
            "Id": "<missing>", "Created": .integer(created), "CreatedBy": .string(createdBy),
            "Tags": .null, "Size": .integer(size), "Comment": .string(comment),
        ])
    }
    return Array(rows.reversed())
}

private func historyString(_ value: JSON, field: String) throws -> String {
    if value == .null { return "" }
    guard case .string(let string) = value else { throw APIError(502, "invalid OCI history \(field)") }
    return string
}

import Foundation

/// A value-semantic JSON tree that can safely cross Swift concurrency boundaries.
public enum JSON: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([JSON])
    case object([String: JSON])

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() {
            self = .null
        } else if let v = try? value.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? value.decode(Int64.self) {
            self = .integer(v)
        } else if let v = try? value.decode(Double.self) {
            self = .number(v)
        } else if let v = try? value.decode(String.self) {
            self = .string(v)
        } else if let v = try? value.decode([JSON].self) {
            self = .array(v)
        } else {
            self = .object(try value.decode([String: JSON].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case .bool(let v): try value.encode(v)
        case .integer(let v): try value.encode(v)
        case .number(let v): try value.encode(v)
        case .string(let v): try value.encode(v)
        case .array(let v): try value.encode(v)
        case .object(let v): try value.encode(v)
        }
    }

    public subscript(_ key: String) -> JSON {
        get { object[key] ?? .null }
        set {
            var values = object
            values[key] = newValue
            self = .object(values)
        }
    }
    public var object: [String: JSON] { if case .object(let v) = self { v } else { [:] } }
    public var array: [JSON] { if case .array(let v) = self { v } else { [] } }
    public var string: String { if case .string(let v) = self { v } else { "" } }
    public var bool: Bool { if case .bool(let v) = self { v } else { false } }
    public var int: Int64 { if case .integer(let v) = self { v } else { 0 } }
    public var strings: [String] { array.map(\.string) }
    public var stringMap: [String: String] { object.mapValues(\.string) }
    public var isEmpty: Bool {
        switch self {
        case .null: true
        case .bool(let v): !v
        case .integer(let v): v == 0
        case .number(let v): v == 0
        case .string(let v): v.isEmpty
        case .array(let v): v.isEmpty
        case .object(let v): v.isEmpty
        }
    }
    public func data() throws -> Data { try JSONEncoder().encode(self) }
    public static func encode<T: Encodable>(_ value: T) throws -> JSON {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var value = encoder.singleValueContainer()
            try value.encode(formatter.string(from: date))
        }
        return try JSONDecoder().decode(JSON.self, from: encoder.encode(value))
    }
    public static func decode(_ data: Data) throws -> JSON { try JSONDecoder().decode(JSON.self, from: data) }
    public static func strings(_ values: [String]) -> JSON { .array(values.map(JSON.string)) }
    public static func strings(_ values: [String: String]) -> JSON { .object(values.mapValues(JSON.string)) }
}
extension JSON: ExpressibleByNilLiteral { public init(nilLiteral: ()) { self = .null } }
extension JSON: ExpressibleByBooleanLiteral { public init(booleanLiteral value: Bool) { self = .bool(value) } }
extension JSON: ExpressibleByIntegerLiteral { public init(integerLiteral value: Int64) { self = .integer(value) } }
extension JSON: ExpressibleByStringLiteral { public init(stringLiteral value: String) { self = .string(value) } }
extension JSON: ExpressibleByArrayLiteral { public init(arrayLiteral elements: JSON...) { self = .array(elements) } }
extension JSON: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, JSON)...) {
        self = .object(Dictionary(uniqueKeysWithValues: elements))
    }
}

public struct APIError: Error, Sendable, CustomStringConvertible, LocalizedError {
    public let status: Int
    public let message: String
    public init(_ status: Int, _ message: String) {
        self.status = status
        self.message = message
    }
    public var description: String { message }
    public var errorDescription: String? { message }
}
func invalid(_ message: String) -> APIError { APIError(400, message) }
func missing(_ kind: String, _ name: String) -> APIError { APIError(404, "No such \(kind): \(name)") }
func conflict(_ message: String) -> APIError { APIError(409, message) }
func unsupported(_ feature: String) -> APIError {
    APIError(501, "DockAir \(dockAirVersion) does not support \(feature); see docs/COMPATIBILITY.md")
}
/// Moby's name characters (`daemon/names`). Container names have no length limit there, so
/// callers pass `limit: nil` for them; network names keep 63.
func checkName(_ name: String, limit: Int? = 63) throws {
    guard name.count <= limit ?? .max,
        name.range(of: "^[A-Za-z0-9][A-Za-z0-9_.-]*$", options: .regularExpression) != nil
    else {
        let length = limit.map { "1–\($0) " } ?? ""
        throw invalid(
            "name must be \(length)letters, digits, dots, underscores or hyphens, starting with a letter or digit")
    }
}
/// Moby's local volume driver sets no length limit; each name is one APFS directory name, at
/// most 255 bytes. Dev Containers names Feature volumes after its 52-character
/// `${devcontainerId}`, so `dind-var-lib-docker-${devcontainerId}` is already 72 characters.
let volumeNameLimit = 255
/// A Compose pod keeps each project volume as one `<name>.ext4` file.
let enginePodVolumeNameLimit = volumeNameLimit - 5
func checkReference(_ ref: String) throws {
    guard !ref.isEmpty, !ref.hasPrefix("-"), !ref.contains(where: { $0.isWhitespace || $0 == "\0" }) else {
        throw invalid("invalid image reference")
    }
}
func imageRepository(_ reference: String) -> String {
    let trimmed =
        reference.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)
        ?? reference
    guard let colon = trimmed.lastIndex(of: ":") else { return trimmed }
    let suffix = trimmed[trimmed.index(after: colon)...]
    if suffix.contains("/") { return trimmed }
    return String(trimmed[..<colon])
}
func imageIsDangling(_ image: JSON) -> Bool {
    let name = image["configuration"]["name"].string
    if name.isEmpty || name.contains("<none>") || name.hasPrefix("sha256:") { return true }
    // Like Docker and Apple's own prune, a digest-only reference has no tag.
    let repository = name.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)[0]
    return !(repository.split(separator: "/").last ?? "").contains(":")
}
func checkFields(_ json: JSON, allowed: Set<String>) throws {
    guard case .object = json else {
        if json == .null { return }
        throw invalid("expected a JSON object")
    }
    for key in json.object.keys.sorted() where !allowed.contains(key) && !json[key].isEmpty {
        throw unsupported("option \(key)")
    }
}
func validateTypes(
    _ json: JSON, strings: [String] = [], bools: [String] = [], ints: [String] = [], arrays: [String] = [],
    maps: [String] = [], stringArrays: [String] = [], stringMaps: [String] = []
) throws {
    for key in strings where json[key] != .null {
        guard case .string = json[key] else { throw invalid("\(key) must be a string") }
    }
    for key in bools where json[key] != .null {
        guard case .bool = json[key] else { throw invalid("\(key) must be a boolean") }
    }
    for key in ints where json[key] != .null {
        guard case .integer = json[key] else { throw invalid("\(key) must be an integer") }
    }
    for key in arrays + stringArrays where json[key] != .null {
        guard case .array = json[key] else { throw invalid("\(key) must be an array") }
    }
    for key in maps + stringMaps where json[key] != .null {
        guard case .object = json[key] else { throw invalid("\(key) must be an object") }
    }
    for key in stringArrays {
        for value in json[key].array {
            guard case .string = value else { throw invalid("\(key) must contain only strings") }
        }
    }
    for key in stringMaps {
        for value in json[key].object.values {
            guard case .string = value else { throw invalid("\(key) must contain only strings") }
        }
    }
}
func nowString() -> String { Date().ISO8601Format() }
func dateString(_ date: Date?) -> String { date?.ISO8601Format() ?? "0001-01-01T00:00:00Z" }
func unixDate(_ value: String) -> Int64 {
    Int64(parsedDate(value)?.timeIntervalSince1970 ?? 0)
}
func parsedDate(_ value: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
}

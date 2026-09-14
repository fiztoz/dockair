import Foundation

/// The adapter changes only exporter fields in Control.Solve. Preserve every
/// other protobuf field, including fields added by newer BuildKit clients.
struct BuildKitField: Sendable {
    let number: Int
    let wire: UInt64
    var bytes: Data

    static func parse(_ input: Data) throws -> [BuildKitField] {
        let data = Array(input)
        var cursor = 0
        func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard cursor < data.count else { throw invalid("truncated BuildKit protobuf") }
                let byte = data[cursor]
                cursor += 1
                guard shift < 63 || byte <= 1 else { throw invalid("overflowing BuildKit protobuf") }
                value |= UInt64(byte & 127) << shift
                if byte < 128 { return value }
            }
            throw invalid("invalid BuildKit protobuf")
        }
        var result: [BuildKitField] = []
        while cursor < data.count {
            let key = try varint()
            let number = key >> 3
            let wire = key & 7
            guard number > 0, number <= 536_870_911 else { throw invalid("invalid protobuf field") }
            var start = cursor
            let length: Int
            switch wire {
            case 0:
                _ = try varint()
                length = cursor - start
                cursor = start
            case 1: length = 8
            case 2:
                let size = try varint()
                guard size <= data.count - cursor else { throw invalid("truncated BuildKit protobuf field") }
                length = Int(size)
                start = cursor
            case 5: length = 4
            default: throw invalid("unsupported BuildKit protobuf wire type")
            }
            guard length <= data.count - cursor else { throw invalid("truncated BuildKit protobuf field") }
            cursor += length
            result.append(.init(number: Int(number), wire: wire, bytes: Data(data[start..<cursor])))
        }
        return result
    }

    static func varint(_ value: UInt64) -> Data {
        var value = value
        var result = Data()
        while value >= 128 {
            result.append(UInt8(value & 127) | 128)
            value >>= 7
        }
        result.append(UInt8(value))
        return result
    }

    var encoded: Data {
        var result = Self.varint(UInt64(number) << 3 | wire)
        if wire == 2 { result.append(Self.varint(UInt64(bytes.count))) }
        result.append(bytes)
        return result
    }
    static func string(_ number: Int, _ value: String) -> Self {
        .init(number: number, wire: 2, bytes: Data(value.utf8))
    }
    var string: String { String(decoding: bytes, as: UTF8.self) }
    static func encode(_ fields: [Self]) -> Data { fields.reduce(into: Data()) { $0.append($1.encoded) } }
}

/// gRPC messages may span HTTP/2 DATA frames, or share one DATA frame.
struct BuildKitMessages {
    var buffered = Data()
    let limit: Int
    init(limit: Int = 16 << 20) { self.limit = limit }
    mutating func append(_ bytes: Data) throws -> [Data] {
        buffered.append(bytes)
        var messages: [Data] = []
        while buffered.count >= 5 {
            guard buffered[0] == 0 else { throw unsupported("compressed BuildKit adapter messages") }
            let size = buffered[1..<5].reduce(0) { $0 << 8 | Int($1) }
            guard size <= limit else { throw APIError(413, "BuildKit message exceeds byte limit") }
            guard buffered.count >= size + 5 else { break }
            messages.append(buffered.subdata(in: 5..<(size + 5)))
            buffered = Data(buffered.dropFirst(size + 5))
        }
        return messages
    }
    func finish() throws {
        guard buffered.isEmpty else { throw invalid("truncated BuildKit gRPC message") }
    }
    static func frame(_ message: Data) -> Data {
        let count = UInt32(message.count)
        return Data([0, UInt8(count >> 24), UInt8((count >> 16) & 255), UInt8((count >> 8) & 255), UInt8(count & 255)])
            + message
    }
    static func bytes(_ data: Data) -> Data {
        frame(BuildKitField(number: 1, wire: 2, bytes: data).encoded)
    }
    static func unwrap(_ data: Data) throws -> Data {
        let fields = try BuildKitField.parse(data)
        return fields.last(where: { $0.number == 1 && $0.wire == 2 })?.bytes ?? Data()
    }
}

/// Buildx treats this label as proof of Docker's containerd image-store
/// integration. Apple's worker alone does not provide that engine contract.
func dockerBuildKitWorkers(_ message: Data) throws -> Data {
    var fields = try BuildKitField.parse(message)
    for index in fields.indices where fields[index].number == 1 && fields[index].wire == 2 {
        let worker = try BuildKitField.parse(fields[index].bytes)
        let filtered = try worker.filter { field in
            guard field.number == 2, field.wire == 2 else { return true }
            let label = try BuildKitField.parse(field.bytes)
            return label.last(where: { $0.number == 1 })?.string != "org.mobyproject.buildkit.worker.snapshotter"
        }
        fields[index].bytes = BuildKitField.encode(filtered)
    }
    return BuildKitField.encode(fields)
}

/// Apple may wrap an imported manifest in an index. Return the descriptor that
/// actually entered its image store so --iidfile is immediately inspectable.
func dockerBuildKitImageID(_ message: Data, descriptor: JSON) throws -> Data {
    let fields = try BuildKitField.parse(message)
    var result = try fields.filter { field in
        guard field.number == 1, field.wire == 2 else { return true }
        let entry = try BuildKitField.parse(field.bytes)
        return !["containerimage.config.digest", "containerimage.digest", "containerimage.descriptor"].contains(
            entry.last(where: { $0.number == 1 })?.string ?? "")
    }
    for (key, value) in [
        ("containerimage.digest", descriptor["digest"].string),
        ("containerimage.descriptor", try descriptor.data().base64EncodedString()),
    ] {
        result.append(.init(number: 1, wire: 2, bytes: BuildKitField.encode([.string(1, key), .string(2, value)])))
    }
    return BuildKitField.encode(result)
}

actor BuildKitExports {
    private struct Export {
        let ref: String
        var importing = false
        var descriptor: JSON?
    }
    private var exports: [String: Export] = [:]

    /// A single Docker image exporter maps to one OCI-layout tar on the reverse
    /// session. Explicit local/cache-only builds remain transparent.
    func rewrite(_ message: Data) throws -> (Data, String?) {
        var fields = try BuildKitField.parse(message)
        let exporters = fields.indices.filter { fields[$0].number == 13 && fields[$0].wire == 2 }
        let legacy = fields.last(where: { $0.number == 3 && $0.wire == 2 })?.string ?? ""
        var selected: Int?
        var attributes: [BuildKitField] = []
        for index in exporters {
            let exporter = try BuildKitField.parse(fields[index].bytes)
            if exporter.last(where: { $0.number == 1 })?.string == "moby" {
                selected = index
                attributes = exporter.filter { $0.number == 2 }
            }
        }
        guard selected != nil || (exporters.isEmpty && legacy == "moby") else { return (message, nil) }
        guard exporters.count <= 1 else { throw unsupported("multiple exporters with Docker-driver image loading") }
        if selected == nil {
            attributes = fields.filter { $0.number == 4 }.map { .init(number: 2, wire: $0.wire, bytes: $0.bytes) }
        }
        for attribute in attributes {
            let entry = try BuildKitField.parse(attribute.bytes)
            let key = entry.last(where: { $0.number == 1 })?.string ?? ""
            let value = entry.last(where: { $0.number == 2 })?.string ?? ""
            switch key {
            case "name":
                for tag in value.split(separator: ",") { try checkReference(String(tag)) }
            case "push", "push-by-digest", "unpack", "store":
                guard value == "false" else { throw unsupported("Docker-driver exporter option \(key)=\(value)") }
            default: throw unsupported("Docker-driver exporter option \(key)")
            }
        }
        let session = fields.last(where: { $0.number == 5 && $0.wire == 2 })?.string ?? ""
        let ref = fields.last(where: { $0.number == 1 && $0.wire == 2 })?.string ?? ""
        guard !session.isEmpty, !ref.isEmpty else { throw invalid("image build needs a session and build reference") }
        guard exports[session] == nil else { throw conflict("an image export is already active for this session") }
        guard exports.count < 32 else { throw APIError(503, "too many active Docker-driver image exports") }
        if let selected {
            fields[selected].bytes = BuildKitField.encode([.string(1, "docker")] + attributes)
        } else {
            fields.removeAll { $0.number == 3 || $0.number == 4 }
            fields.append(.string(3, "docker"))
            fields += attributes.map { .init(number: 4, wire: $0.wire, bytes: $0.bytes) }
        }
        exports[session] = Export(ref: newID())
        return (BuildKitField.encode(fields), session)
    }
    func contains(_ session: String, exporter: String) -> Bool {
        exports[session] != nil && (exporter.isEmpty || exporter == "0")
    }
    func claim(_ session: String, exporter: String) throws -> String? {
        guard contains(session, exporter: exporter), let entry = exports[session] else { return nil }
        guard !entry.importing else { throw conflict("image exporter has already started") }
        exports[session]?.importing = true
        return entry.ref
    }
    func imported(_ session: String, ref: String, descriptor: JSON) throws {
        guard exports[session]?.ref == ref else { throw conflict("build ended before image import completed") }
        guard descriptor["digest"].string.hasPrefix("sha256:") else {
            throw APIError(502, "imported image has no digest")
        }
        exports[session]?.descriptor = descriptor
    }
    func descriptor(_ session: String) throws -> JSON {
        guard let descriptor = exports[session]?.descriptor else {
            throw APIError(502, "build returned before image import completed")
        }
        return descriptor
    }
    func finish(_ session: String?) {
        if let session { exports.removeValue(forKey: session) }
    }
}

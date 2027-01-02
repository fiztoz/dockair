import DockAirCore
import Foundation

enum ResourceKind: String, CaseIterable, Identifiable, Sendable {
    case image, volume, network
    var id: String { rawValue }
    var title: String { rawValue.capitalized + "s" }
    var symbol: String {
        switch self {
        case .image: "square.stack.3d.up"
        case .volume: "externaldrive"
        case .network: "network"
        }
    }
}

struct ResourceRow: Identifiable, Equatable, Sendable {
    let kind: ResourceKind
    let id: String
    let name: String
    let summary: String

    func validID() -> Bool {
        switch kind {
        case .image: id.wholeMatch(of: /sha256:[0-9a-f]{64}/) != nil
        case .network: id == "dockair-default" || id.wholeMatch(of: /[0-9a-f]{64}/) != nil
        case .volume: id == name && id.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9_.-]*/) != nil
        }
    }
}

struct ResourceSnapshot: Sendable, Equatable {
    static let marker = "io.dockair.desktop.volume"
    let row: ResourceRow
    private(set) var fields: [String: String]
    private let identity: JSON
    private var liveEndpoints: [String: JSON]?
    private(set) var removable: Bool
    let connectable: Bool

    init(_ row: ResourceRow, data: Data) throws {
        let records = try JSON.decode(data).array
        guard records.count == 1, let record = records.first, row.validID() else { throw Self.changed }
        self.row = row
        var values = ["Created": record["Created"].string, "Driver": record["Driver"].string]
        let labels = record["Labels"]
        if row.kind != .image && labels != .null {
            guard labels == .strings(labels.stringMap) else {
                throw Self.changed
            }
        }
        let project = labels["com.docker.compose.project"] != .null
        switch row.kind {
        case .image:
            guard record["Id"].string == row.id else { throw Self.changed }
            // Lossy JSON accessors turn a missing or malformed collection into an empty one.
            func references(_ key: String) throws -> [String] {
                let raw = record[key]
                let values = raw.strings
                guard raw == .strings(values), !values.contains("") else { throw Self.changed }
                return values.sorted()
            }
            let tags = try references("RepoTags")
            let digests = try references("RepoDigests")
            guard tags.contains(row.name) || (tags.isEmpty && row.name.hasSuffix(":<none>")) else {
                throw Self.changed
            }
            values["Tags"] = tags.joined(separator: "\n")
            values["Digests"] = digests.joined(separator: "\n")
            values["Architecture"] = record["Architecture"].string
            values["OS"] = record["Os"].string
            identity = [.strings(tags), .strings(digests)]
            // Removal by ID can remove several references. Never offer it for multi-tag images.
            connectable = false
            removable = tags == [row.name] && digests.count <= 1 && !row.name.hasSuffix(":<none>")
        case .volume:
            guard record["Name"].string == row.id else { throw Self.changed }
            let created = record["CreatedAt"].string
            values["Created"] = created
            values["Scope"] = record["Scope"].string
            let marker = record["Labels"][Self.marker].string
            identity = [
                record["Labels"], record["Options"], record["Driver"], record["Scope"], record["Mountpoint"],
                record["CreatedAt"],
            ]
            connectable = false
            removable =
                UUID(uuidString: marker) != nil && !created.isEmpty && !project
                && record["Driver"].string == "local" && record["Scope"].string == "local"
                && (record["Options"] == .null || record["Options"] == [:])
        case .network:
            guard record["Id"].string == row.id, record["Name"].string == row.name else { throw Self.changed }
            let configs = record["IPAM"]["Config"].array
            values["Subnets"] = configs.map { $0["Subnet"].string }.joined(separator: ", ")
            values["Internal"] = record["Internal"].bool ? "Yes" : "No"
            guard case .object(let endpoints) = record["Containers"] else { throw Self.changed }
            values["Live endpoints"] = String(endpoints.count)
            liveEndpoints = endpoints
            identity = [record["Created"], record["Driver"], record["Labels"], record["IPAM"]]
            connectable = row.id != "dockair-default" && !project && record["Driver"].string == "bridge"
            removable = false
            if connectable && !endpoints.isEmpty { values["Removal"] = "In use by a running container." }
        }
        fields = values.filter { !$0.value.isEmpty }
    }

    // Inspect lists live endpoints only. The gateway's unused filter also sees saved and native attachments.
    fileprivate mutating func checkNetworkUsage(_ request: Fleet.Request) async throws {
        guard connectable, liveEndpoints?.isEmpty == true else { return }
        let result = try await request([
            "network", "ls", "--no-trunc", "--filter", "id=" + row.id, "--filter", "dangling=true",
            "--format", "{{.ID}}",
        ])
        if result.isEmpty {
            fields["Removal"] = "Unavailable. Check for created or stopped containers using this network."
        } else {
            guard result == Data((row.id + "\n").utf8) || result == Data(row.id.utf8) else { throw Self.changed }
            removable = true
        }
    }

    static var changed: APIError { APIError(409, "The resource changed. Refresh and inspect it again.") }
}

struct ResourceCatalog: Sendable {
    let request: Fleet.Request
    init(request: @escaping Fleet.Request = DesktopClient().run) { self.request = request }

    func list(_ kind: ResourceKind) async throws -> [ResourceRow] {
        let flags = kind == .volume ? [] : ["--no-trunc"]
        let data = try await request([kind.rawValue, "ls"] + flags + ["--format", "{{json .}}"])
        var rows: [ResourceRow] = []
        var seen = Set<String>()
        for line in data.split(separator: 10) {
            let item = try JSON.decode(Data(line))
            let id = item[kind == .volume ? "Name" : "ID"].string
            let name = kind == .image ? item["Repository"].string + ":" + item["Tag"].string : item["Name"].string
            let row = ResourceRow(
                kind: kind, id: id, name: name, summary: item[kind == .image ? "Size" : "Driver"].string)
            guard row.validID(), !name.isEmpty, name != ":" else { throw ResourceSnapshot.changed }
            if seen.insert(id).inserted { rows.append(row) } else if kind != .image { throw ResourceSnapshot.changed }
        }
        return rows
    }

    func inspect(_ row: ResourceRow) async throws -> ResourceSnapshot {
        guard row.validID() else { throw ResourceSnapshot.changed }
        let data = try await request([row.kind.rawValue, "inspect", row.id])
        var snapshot = try ResourceSnapshot(row, data: data)
        try await snapshot.checkNetworkUsage(request)
        return snapshot
    }

    func create(_ kind: ResourceKind, name: String) async throws {
        if kind == .image {
            try validateReference(name)
            try Task.checkCancellation()
            _ = try await request(["image", "pull", "--quiet", name])
            return
        }
        guard name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.-]{1,127}/) != nil else {
            throw APIError(
                400, "Use 2–128 letters, numbers, dots, underscores or hyphens. Start with a letter or number.")
        }
        guard try await !list(kind).contains(where: { $0.name == name }) else {
            throw APIError(409, "Name already in use.")
        }
        try Task.checkCancellation()
        if kind == .network {
            _ = try await request(["network", "create", name])
        } else {
            let token = UUID().uuidString
            _ = try await request(["volume", "create", "--label", ResourceSnapshot.marker + "=" + token, name])
            let row = ResourceRow(kind: .volume, id: name, name: name, summary: "local")
            let data = try await request(["volume", "inspect", name])
            let snapshot = try ResourceSnapshot(row, data: data)
            guard snapshot.removable,
                try JSON.decode(data).array.first?["Labels"][ResourceSnapshot.marker].string == token
            else { throw ResourceSnapshot.changed }
        }
    }

    func tag(_ snapshot: ResourceSnapshot, as name: String) async throws {
        try validateReference(name)
        guard snapshot.row.kind == .image, try await inspect(snapshot.row) == snapshot else {
            throw ResourceSnapshot.changed
        }
        try Task.checkCancellation()
        _ = try await request(["image", "tag", snapshot.row.id, name])
    }

    func remove(_ snapshot: ResourceSnapshot) async throws {
        guard snapshot.removable, try await inspect(snapshot.row) == snapshot else { throw ResourceSnapshot.changed }
        try Task.checkCancellation()
        _ = try await request([snapshot.row.kind.rawValue, "rm", snapshot.row.id])
    }

    func connect(_ snapshot: ResourceSnapshot, to machine: Machine) async throws {
        guard snapshot.connectable, machine.state == "created" else {
            throw ResourceSnapshot.changed
        }
        let data = try await request(["ps", "--all", "--no-trunc", "--format", "json"])
        guard try Machine.list(data).contains(machine), try await inspect(snapshot.row) == snapshot else {
            throw ResourceSnapshot.changed
        }
        try Task.checkCancellation()
        _ = try await request(["network", "connect", snapshot.row.id, machine.id])
    }

    private func validateReference(_ name: String) throws {
        guard name.utf8.count <= 512, name.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9._:\/-]*/) != nil else {
            throw APIError(400, "Enter a repository and optional tag, without spaces or flags.")
        }
    }
}

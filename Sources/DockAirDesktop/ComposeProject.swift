import DockAirCore
import Foundation

struct ComposeProject: Identifiable, Sendable {
    struct Member: Identifiable, Sendable {
        let id: String
        let name: String
        let state: String
        let service: String
        let number: String
        let health: String
        let hash: String
        let directory: String
        let files: String
        let oneOff: String

        func matches(_ other: Member) -> Bool {
            id == other.id && name == other.name && service == other.service && number == other.number
                && hash == other.hash && directory.utf8.elementsEqual(other.directory.utf8)
                && files.utf8.elementsEqual(other.files.utf8) && oneOff == other.oneOff
        }
    }

    let name: String
    let members: [Member]
    var id: String { name }
    var services: [String] { Set(members.map(\.service)).sorted() }
    var running: Int { members.filter { $0.state == "running" }.count }

    // Labels describe existing containers, never paths to open or arguments for `compose up`.
    var manageable: Bool { readOnlyReason == nil }
    var readOnlyReason: String? {
        guard let first = members.first, first.directory.hasPrefix("/"), first.files.hasPrefix("/") else {
            return "Missing or invalid project paths"
        }
        guard name.wholeMatch(of: /[a-z0-9][a-z0-9_-]*/) != nil else { return "Invalid project name" }
        var replicas = Set<String>()
        var hashes: [String: String] = [:]
        for member in members {
            guard member.oneOff == "false" else { return "Missing or invalid one-off label" }
            guard member.directory.utf8.elementsEqual(first.directory.utf8),
                member.files.utf8.elementsEqual(first.files.utf8)
            else { return "Project paths differ between containers" }
            guard member.service.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9_.-]*/) != nil else {
                return "Missing or invalid service name"
            }
            guard member.number.wholeMatch(of: /[1-9][0-9]*/) != nil else {
                return "Missing or invalid replica number"
            }
            guard replicas.insert(member.service + "/" + member.number).inserted else {
                return "Duplicate replica number within a service"
            }
            guard member.hash.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
                return "Missing or invalid configuration hash"
            }
            if let hash = hashes[member.service], hash != member.hash {
                return "Configuration hashes differ within a service"
            }
            hashes[member.service] = member.hash
        }
        return nil
    }

    static func parse(_ data: Data) throws -> [Self] {
        var groups: [String: [Member]] = [:]
        var ids = Set<String>()
        for line in data.split(separator: 10) {
            let row = try JSON.decode(Data(line))
            let id = row["ID"].string
            let project = row["Project"].string
            let oneOff = row["OneOff"].string.lowercased()
            guard id.wholeMatch(of: /[a-f0-9]{64}/) != nil, ids.insert(id).inserted else {
                throw APIError(502, "Compose inventory requires unique, full container IDs.")
            }
            if oneOff == "true" || project.isEmpty { continue }
            let member = Member(
                id: id, name: row["Names"].string, state: row["State"].string, service: row["Service"].string,
                number: row["Number"].string, health: row["Health"].string, hash: row["Hash"].string,
                directory: row["Directory"].string, files: row["Files"].string, oneOff: oneOff)
            groups[project, default: []].append(member)
        }
        return groups.map { name, members in
            Self(
                name: name, members: members.sorted { ($0.service, $0.number, $0.id) < ($1.service, $1.number, $1.id) })
        }.sorted { $0.name < $1.name }
    }

    static let arguments: [String] = {
        let labels = [
            "Project": "project", "Service": "service", "OneOff": "oneoff", "Hash": "config-hash",
            "Number": "container-number", "Directory": "project.working_dir", "Files": "project.config_files",
        ]
        var fields = ["ID", "Names", "State"].map { "\"\($0)\":{{json .\($0)}}" }
        fields.append("\"Health\":{{json .HealthStatus}}")
        for (field, label) in labels.sorted(by: { $0.key < $1.key }) {
            fields.append("\"\(field)\":{{json (.Label \"com.docker.compose.\(label)\")}}")
        }
        return [
            "ps", "--all", "--no-trunc", "--filter", "label=com.docker.compose.project", "--format",
            "{" + fields.joined(separator: ",") + "}",
        ]
    }()

    struct Plan: Identifiable, Sendable {
        let id = UUID()
        let project: ComposeProject
        let action: Fleet.Action
        let targets: [Member]

        init?(_ project: ComposeProject, action: Fleet.Action, service: String? = nil) {
            guard project.manageable else { return nil }
            let scope = project.members.filter { service == nil || $0.service == service }
            guard scope.allSatisfy({ ["running", "exited", "created"].contains($0.state) }) else { return nil }
            if action == .remove && scope.contains(where: { $0.state != "exited" }) { return nil }
            targets = scope.filter { ($0.state == "running") == (action == .stop || action == .restart) }
            guard !targets.isEmpty else { return nil }
            self.project = project
            self.action = action
        }

        func verify(_ live: [ComposeProject], completed: Set<String>) throws {
            let expected = project.members.filter { action != .remove || !completed.contains($0.id) }
            guard let current = live.first(where: { $0.name == project.name }), current.manageable,
                current.members.count == expected.count
            else { throw Self.changed }
            for (before, now) in zip(expected, current.members) {
                let state = completed.contains(before.id) ? (action == .stop ? "exited" : "running") : before.state
                guard before.matches(now), now.state == state else { throw Self.changed }
            }
        }

        static var changed: APIError { APIError(409, "Project membership, configuration labels or state changed.") }
    }
}

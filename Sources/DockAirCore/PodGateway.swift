import Darwin
import Foundation
import SystemPackage

/// A live observation from the same user's pod supervisor. These records are
/// never written to Store or passed to a stock ContainerRuntime operation.
struct PodGatewayMember: Sendable {
    let id: String
    let project: String
    let generation: String
    let service: String
    let state: String
    let imageID: String
    let record: ContainerRecord
    let row: JSON
    var health: JSON?

    var config: JSON { record.config }
    private var sharesNetworkNamespace: Bool { row["networkMode"].string.hasPrefix("container:") }

    init(_ row: JSON) throws {
        id = row["id"].string
        project = row["project"].string
        generation = row["generation"].string
        service = row["service"].string
        state = row["state"].string
        imageID = row["imageID"].string
        let canonical = project + "-" + service + "-1"
        let previous = row["replaces"].string
        let staged =
            row["engineConfig"] != .null && previous.count == 64
            && previous.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            && row["name"].string == previous.prefix(12) + "_" + canonical
        guard id.count == 64, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
            generation.count == 24, generation.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
            row["name"].string == canonical || staged, case .integer(let created) = row["created"],
            ["running", "restarting", "created", "exited", "dead"].contains(state)
        else { throw APIError(502, "Invalid pod inventory member") }
        try ComposePodPlan.validateProjectName(project)
        try checkName(service, limit: 64)
        self.row = row
        let mounts = row["mounts"].array.map {
            let destination = $0["Destination"].string
            let bindMode = row["engineConfig"]["HostConfig"]["Binds"].strings.compactMap { bind -> String? in
                let parts = bind.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 3, parts[0].hasPrefix("/"),
                    FilePath(parts[1]).lexicallyNormalized().string == destination,
                    parts[2].split(separator: ",").contains(where: {
                        BindConsistency(rawValue: String($0)) != nil
                    })
                else { return nil }
                return parts[2]
            }.first
            return ResolvedMount(
                type: $0["Type"].string, name: $0["Name"].string, source: $0["Source"].string,
                destination: destination, rw: $0["RW"].bool, anonymous: false, bindMode: bindMode)
        }
        var config: JSON = [
            "Image": row["image"], "Labels": row["labels"], "User": row["user"], "WorkingDir": row["workingDir"],
            "Entrypoint": row["entrypoint"], "Cmd": row["args"] == .null ? row["command"] : row["args"],
            "Env": row["environment"], "Tty": false, "OpenStdin": false,
            "HostConfig": [
                "NetworkMode": row["networkMode"],
                "RestartPolicy": ["Name": row["restart"], "MaximumRetryCount": 0],
                "LogConfig": ["Type": "local", "Config": [:]],
            ],
        ]
        let bindings = Self.bindings(row["publishedPorts"].array)
        if !bindings.isEmpty {
            config["HostConfig"]["PortBindings"] = bindings
        }
        let exposed = Set(row["exposedPorts"].strings).union(bindings.object.keys)
        if !exposed.isEmpty {
            config["ExposedPorts"] = .object(Dictionary(uniqueKeysWithValues: exposed.map { ($0, [:]) }))
        }
        if case .object(var submitted) = row["engineConfig"] {
            submitted["Labels"] = config["Labels"]
            var host = submitted["HostConfig"] ?? [:]
            host["NetworkMode"] = row["networkMode"]
            if !bindings.isEmpty { host["PortBindings"] = bindings }
            submitted["HostConfig"] = host
            config = .object(submitted)
        }
        var record = ContainerRecord(
            id: id, name: row["name"].string, runtimeName: "",
            created: Date(timeIntervalSince1970: Double(created)).ISO8601Format(),
            config: config, platform: "linux/arm64", mounts: mounts)
        if case .integer(let code) = row["exitCode"] { record.exitCode = Int32(exactly: code) }
        record.restartCount = Int(row["restartCount"].int)
        self.record = record
    }

    private var dockerNetworkSettings: JSON {
        if case .array(let endpoints) = row["endpoints"] {
            var networks: [String: JSON] = [:]
            for endpoint in endpoints {
                networks[endpoint["name"].string] = [
                    "NetworkID": endpoint["id"], "EndpointID": endpoint["endpointID"],
                    "IPAddress": endpoint["address"], "IPPrefixLen": endpoint["prefixLength"],
                    "Gateway": endpoint["gateway"], "Aliases": endpoint["aliases"],
                ]
            }
            return [
                "Networks": .object(networks), "Ports": dockerPorts(record).1,
                "IPAddress": "", "Gateway": "",
            ]
        }
        // Docker's container network mode has no independent endpoint.
        return row["networkMode"] == "none"
            ? networkSettings(record, nil, networks: [:])
            : ["Networks": [:], "Ports": [:], "IPAddress": "", "Gateway": ""]
    }

    private static func bindings(_ ports: [JSON]) -> JSON {
        var result: [String: [JSON]] = [:]
        for port in ports {
            let key = "\(port["target"].int)/\(port["protocol"].string)"
            result[key, default: []].append([
                "HostIp": port["hostIP"], "HostPort": .string(String(port["published"].int)),
            ])
        }
        return .object(result.mapValues(JSON.array))
    }

    func matchesNetwork(_ selectors: [String]?, networks: [String: JSON]) -> Bool {
        if case .array(let endpoints) = row["endpoints"] {
            return matches(selectors) { value in
                endpoints.contains { $0["name"].string == value || $0["id"].string.hasPrefix(value) }
            }
        }
        if sharesNetworkNamespace { return (selectors ?? []).isEmpty }
        return matchesContainerNetworks(record, networks: networks, selectors)
    }

    func matchesPorts(_ filter: ContainerPortFilter) -> Bool {
        // A follower retains the image's Config.ExposedPorts but has no operational port map of its own.
        if sharesNetworkNamespace { return filter.publish.isEmpty && filter.expose.isEmpty }
        return filter.matches(record)
    }

    var summary: JSON {
        var result = containerSummary(record, nil, networks: [:])
        result["State"] = .string(state)
        // The pod inventory records no finish time, so a stopped member shows only its state.
        result["Status"] = .string(
            state == "running"
                ? runningStatusText(started: row["startedAt"].optionalString, health: health) : state.capitalized)
        result["ImageID"] = .string(imageID)
        result["Command"] = .string(row["command"].strings.joined(separator: " "))
        result["NetworkSettings"] = dockerNetworkSettings
        if sharesNetworkNamespace { result["Ports"] = [] }
        return result
    }

    var inspect: JSON {
        var result = containerInspect(record, nil, networks: [:])
        result["Image"] = .string(imageID)
        result["Path"] = .string(row["command"].strings.first ?? "")
        result["Args"] = .strings(Array(row["command"].strings.dropFirst()))
        result["NetworkSettings"] = dockerNetworkSettings
        result["State"]["Status"] = .string(state)
        result["State"]["Running"] = .bool(state == "running" || state == "restarting")
        result["State"]["Restarting"] = .bool(state == "restarting")
        result["State"]["Dead"] = .bool(state == "dead")
        let exitCode = state == "dead" || state == "exited" ? record.exitCode ?? -1 : 0
        result["State"]["ExitCode"] = .integer(Int64(exitCode))
        result["State"]["Error"] = .string(row["error"].string)
        if let health { result["State"]["Health"] = health }
        if let started = row["startedAt"].optionalString { result["State"]["StartedAt"] = .string(started) }
        return result
    }

}

extension Gateway {
    /// Resolve stock-only endpoints against the combined namespace. A short ID
    /// shared by a stock container and a pod must never mutate the stock VM.
    func stockContainer(_ ref: String) async throws -> ContainerRecord {
        if try await podMember(ref) != nil {
            throw unsupported("this Docker operation on a Compose pod member")
        }
        return try store.container(ref)
    }

    func podHelperPath() throws -> String {
        if let podHostPath { return podHostPath }
        let binary = try logCollector ?? executablePath(CommandLine.arguments[0])
        return try podHostLocation(
            executable: URL(fileURLWithPath: binary), override: ProcessInfo.processInfo.environment["DOCKAIR_POD_HOST"])
    }

    func podMembers(details: Bool = false) async throws -> [String: PodGatewayMember] {
        let receipts = store.snapshot().enginePodContainers
        var members: [String: PodGatewayMember] = [:]
        for (id, receipt) in receipts where !receipt["removed"].bool {
            members[id] = try PodGatewayMember(pendingEnginePodRow(receipt, receipts: receipts))
        }
        let directory = store.directory + "/pods"
        var info = stat()
        if lstat(directory, &info) != 0 && errno == ENOENT {
            observePodHealth(members)
            return members
        }
        let helper = try podHelperPath()
        let arguments = ["-B", helper, "inventory", "--state-dir", directory] + (details ? ["--details"] : [])
        let process = try await ProcessRunner(binary: "python3").run(arguments)
        guard process.code == 0 else { throw APIError(503, "Could not read the live Compose pod inventory") }
        guard case .array(let rows) = try JSON.decode(process.stdout) else {
            throw APIError(502, "Invalid pod inventory")
        }
        for var row in rows {
            if row["engineManaged"].bool {
                let id = row["id"].string
                guard let receipt = receipts[id], !receipt["removed"].bool else { continue }
                guard row["project"] == receipt["project"], row["service"] == receipt["service"] else {
                    throw conflict("Engine container identity changed")
                }
                row["engineConfig"] = receipt["configuration"]
                if let owner = receipt["boundOwnerID"].optionalString {
                    row["networkMode"] = .string("container:" + owner)
                }
                row["name"] = receipt["name"]
                row["replaces"] = receipt["replaces"]
                members[id] = try PodGatewayMember(row)
                continue
            }
            let member = try PodGatewayMember(row)
            guard members.updateValue(member, forKey: member.id) == nil else {
                throw conflict("duplicate pod container ID")
            }
        }
        observePodHealth(members)
        for id in podHealthIDs {
            if let state = healthStates[id], members[id]?.row["runID"].optionalString == state.runID {
                members[id]?.health = state.json
            }
        }
        return members
    }

    private func pendingEnginePodRow(_ receipt: JSON, receipts: [String: JSON]) -> JSON {
        let config = receipt["configuration"]
        let member = receipt["member"]
        let id = receipt["id"].string
        let service = receipt["service"]
        let project = receipt["project"]
        var networkMode = member["networkAttachments"].array.first?["name"] ?? "none"
        if let bound = receipt["boundOwnerID"].optionalString {
            networkMode = .string("container:" + bound)
        } else if member["namespaceOwner"] != service,
            let owner = receipts.values.first(where: {
                $0["project"] == project && $0["service"] == member["namespaceOwner"] && !$0["removed"].bool
            })
        {
            networkMode = .string("container:" + owner["id"].string)
        }
        let mounts: [JSON] = member["mounts"].array.map { mount in
            let name = mount["source"].string
            var projected: JSON = [
                "Type": mount["type"], "Destination": mount["destination"], "Source": mount["source"],
                "RW": .bool(!mount["readOnly"].bool),
            ]
            if mount["type"] == "volume" {
                projected["Name"] = .string(name)
                let path =
                    mount["externalDirectory"] == .null
                    ? store.directory + "/pods/" + project.string + "/volumes/" + name + ".ext4"
                    : store.directory + "/volumes/" + name + "/_data"
                projected["Source"] = .string(path)
                projected["Driver"] = "local"
            }
            return projected
        }
        let networks = store.snapshot().enginePodNetworks
        let endpoints: [JSON] = member["networkAttachments"].array.compactMap { endpoint in
            guard let net = networks.values.first(where: { $0["Name"] == endpoint["name"] }) else { return nil }
            return [
                "name": net["Name"], "id": net["Id"], "aliases": endpoint["aliases"], "endpointID": "",
                "address": "", "prefixLength": 0, "gateway": "",
            ]
        }
        return [
            "id": receipt["id"], "service": service, "project": project, "name": receipt["name"],
            "replaces": receipt["replaces"],
            "generation": .string(String(id.prefix(24))), "created": receipt["created"],
            "state": receipt["started"].bool ? "exited" : "created",
            "image": config["Image"], "imageID": receipt["imageID"], "labels": config["Labels"],
            "mounts": .array(mounts),
            "command": .strings(config["Entrypoint"].strings + config["Cmd"].strings), "args": config["Cmd"],
            "entrypoint": config["Entrypoint"], "user": config["User"], "workingDir": config["WorkingDir"],
            "endpoints": .array(endpoints), "networkMode": networkMode, "engineConfig": config,
        ]
    }

    func podMember(_ ref: String, details: Bool = false) async throws -> PodGatewayMember? {
        let selector = ref.hasPrefix("/") ? String(ref.dropFirst()) : ref
        let possibleID =
            (4...64).contains(selector.utf8.count)
            && selector.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        guard possibleID || selector.hasSuffix("-1") else { return nil }
        var snapshot = store.snapshot()
        let stock = try? snapshot.container(ref)
        if stock?.id == selector { return nil }
        let members: [String: PodGatewayMember]
        do { members = try await podMembers(details: details) } catch {
            if stock != nil, !Task.isCancelled { return nil }
            throw error
        }
        if members.isEmpty { return nil }
        try snapshot.includePodMembers(members)
        do { return members[try snapshot.container(ref).id] } catch let error as APIError where error.status == 404 {
            return nil
        }
    }
}

extension Snapshot {
    mutating func includePodMembers(_ members: [String: PodGatewayMember]) throws {
        for (id, member) in members {
            guard containers.updateValue(member.record, forKey: id) == nil else {
                throw conflict("duplicate container ID")
            }
        }
    }
}

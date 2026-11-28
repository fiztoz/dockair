import Foundation

/// Volume list uses Moby's GetBoolOrDefault, not the network-list single-spelling rule.
/// A present key must select one recognized polarity; unrelated spellings do not select one.
private func volumeListDangling(_ values: [String]?) throws -> Bool? {
    guard let values else { return nil }
    let unused = values.contains { $0 == "true" || $0 == "1" }
    let referenced = values.contains { $0 == "false" || $0 == "0" }
    guard unused != referenced else { throw invalid("invalid filter 'dangling'") }
    return unused
}

extension Gateway {
    /// Resolve host-only attachments from the same live inventory used to verify ownership.
    /// A single native network can also be used directly by Docker through NetworkMode.
    @discardableResult
    func verifyMultipleNetworkOwnership(_ names: Set<String>, resolveSingle: Bool = false) async throws -> [String] {
        guard names.count > 1 || (resolveSingle && names.count == 1 && names != ["none"]) else { return [] }
        let stored = store.snapshot().networks.values
        let live = Dictionary(grouping: try await runtime.networks(), by: { $0["id"].string })
        var internalNames: [String] = []
        for name in names {
            if name == "bridge" || name == "default" {
                guard names.count == 1 || live["default"]?.count == 1 else {
                    throw conflict("built-in bridge network is missing")
                }
                if let network = live["default"]?.first, networkIsInternal(network, record: nil) {
                    internalNames.append("bridge")
                }
                continue
            }
            let owned = stored.filter { $0["Name"].string == name }
            if names.count == 1 && owned.isEmpty {
                if let network = live[name]?.first, networkIsInternal(network, record: nil) {
                    internalNames.append(name)
                }
                continue
            }
            guard owned.count == 1, let candidates = live[name], candidates.count == 1,
                candidates[0]["configuration"]["labels"]["io.dockair.id"].string == owned[0]["ID"].string
            else { throw conflict("container network is missing or its ownership changed: \(name)") }
            if networkIsInternal(candidates[0], record: owned[0]) { internalNames.append(name) }
        }
        return internalNames.sorted()
    }

    func createVolume(_ request: Request) throws -> Response {
        let q = try request.json()
        try checkFields(q, allowed: ["Name", "Driver", "DriverOpts", "Labels"])
        try validateTypes(q, strings: ["Name", "Driver"], stringMaps: ["DriverOpts", "Labels"])
        if let response = try createEnginePodVolume(q) { return response }
        let (volume, created) = try store.createVolume(
            name: q["Name"].string, labels: q["Labels"], options: q["DriverOpts"], driver: q["Driver"].string)
        if created { emitVolumeEvent("create", volume: volume) }
        return try Response(201, json: volume)
    }

    /// Create retains DockAir's label attributes; the stored driver wins over a like-named label.
    func emitVolumeEvent(_ action: String, volume: JSON) {
        var attributes: JSON = action == "create" ? volume["Labels"] : [:]
        attributes["driver"] = volume["Driver"]
        emit("volume", action, volume["Name"].string, labels: attributes)
    }

    func listVolumes(_ request: Request) throws -> Response {
        let filters = try request.filters(["name", "label", "driver", "dangling"])
        let dangling = try volumeListDangling(filters["dangling"])
        let snapshot = store.snapshot()
        let used =
            dangling == nil
            ? []
            : Set(snapshot.containers.values.flatMap { $0.mounts.map(\.name) }).union(
                snapshot.enginePodVolumeNamesInUse)
        let all = Array(snapshot.volumes.values) + snapshot.enginePodVolumes.values.map(publicEnginePodVolume)
        let volumes = all.sorted { $0["Name"].string < $1["Name"].string }.filter { volume in
            if let dangling {
                let isUnused = !used.contains(volume["Name"].string)
                guard isUnused == dangling else { return false }
            }
            return matches(filters["name"], { volume["Name"].string.contains($0) })
                && matches(filters["driver"], { $0 == "local" }) && matchesLabels(volume["Labels"], filters["label"])
        }
        return try Response(json: ["Volumes": .array(volumes), "Warnings": []])
    }
    func listNetworks(_ request: Request) async throws -> Response {
        let filters = try request.filters(["id", "name", "label", "driver", "type", "scope", "dangling"])
        let dangling = try networkListDangling(filters["dangling"])
        let snapshot = store.snapshot()
        let native = try await runtime.networks()
        var customIDs: [String: String] = [:]
        var result: [JSON] = try native.compactMap { native in
            let record = snapshot.networks.values.first { $0["Name"].string == native["id"].string }
            guard record != nil || native["id"].string == "default" else { return nil }
            let result = networkObject(native, record: record)
            guard matches(filters["name"], { result["Name"].string.contains($0) }),
                matches(filters["id"], { result["Id"].string.hasPrefix($0) }),
                matchesLabels(result["Labels"], filters["label"]), matches(filters["driver"], { $0 == "bridge" }),
                matches(filters["scope"], { $0 == result["Scope"].string }),
                matches(filters["type"], { record == nil ? $0 == "builtin" : $0 == "custom" })
            else { return nil }
            if dangling != nil, let record {
                let id = record["ID"].string
                guard !id.isEmpty, native["configuration"]["labels"]["io.dockair.id"].string == id else {
                    throw conflict("network ownership changed: \(result["Name"].string)")
                }
                customIDs[result["Name"].string] = id
            }
            return result
        }
        let projectNetworks = try await podNetworkObjects().filter { row in
            matches(filters["name"], { row["Name"].string.contains($0) })
                && matches(filters["id"], { row["Id"].string.hasPrefix($0) })
                && matchesLabels(row["Labels"], filters["label"]) && matches(filters["driver"], { $0 == "bridge" })
                && matches(filters["scope"], { $0 == "local" }) && matches(filters["type"], { $0 == "custom" })
        }
        result.append(contentsOf: projectNetworks)
        guard let dangling else { return try Response(json: .array(result)) }
        let attached = customIDs.isEmpty ? [] : try await runtime.containers()
        let used = usedNetworkListNames(customIDs: customIDs, snapshot: snapshot, native: attached)
        return try Response(
            json: .array(
                result.filter { row in
                    if snapshot.enginePodNetworks[row["Id"].string] != nil {
                        return dangling == !enginePodNetworkInUse(row, snapshot: snapshot)
                    }
                    let name = row["Name"].string
                    return dangling
                        == (row["Containers"].object.isEmpty && customIDs[name] != nil && !used.contains(name))
                }))
    }
    func createNetwork(_ request: Request) async throws -> Response {
        let q = try request.json()
        if let response = try await createEnginePodNetwork(q) { return response }
        try checkFields(
            q,
            allowed: [
                "Name", "Driver", "CheckDuplicate", "Internal", "EnableIPv6", "Attachable", "Ingress", "Options",
                "Labels", "IPAM",
            ])
        try validateTypes(
            q, strings: ["Name", "Driver"],
            bools: ["CheckDuplicate", "Internal", "EnableIPv6", "Attachable", "Ingress"],
            maps: ["IPAM"], stringMaps: ["Options", "Labels"])
        let name = q["Name"].string
        try checkName(name)
        if try await podNetworkObjects().contains(where: { $0["Name"].string.lowercased() == name.lowercased() }) {
            throw conflict("network already exists: " + name)
        }
        if ["bridge", "default", "dockair-default", "none", "host"].contains(name) {
            throw conflict("reserved network name")
        }
        if !["", "bridge"].contains(q["Driver"].string) || q["EnableIPv6"].bool || q["Attachable"].bool
            || q["Ingress"].bool || !q["Options"].isEmpty
        {
            throw unsupported("network driver options, IPv6, overlay or attachable networks")
        }
        if q["Labels"].object.keys.contains(where: { $0.hasPrefix("io.dockair.") }) {
            throw invalid("labels prefixed io.dockair. are reserved")
        }
        let ipam = q["IPAM"]
        try checkFields(ipam, allowed: ["Driver", "Options", "Config"])
        try validateTypes(ipam, strings: ["Driver"], arrays: ["Config"], maps: ["Options"])
        if !["", "default"].contains(ipam["Driver"].string) || !ipam["Options"].isEmpty
            || ipam["Config"].array.count > 1
        {
            throw unsupported("custom IPAM")
        }
        var subnet = ""
        for entry in ipam["Config"].array {
            try checkFields(entry, allowed: ["Subnet", "Gateway", "IPRange"])
            try validateTypes(entry, strings: ["Subnet", "Gateway", "IPRange"])
            if !entry["IPRange"].isEmpty { throw unsupported("custom IPAM ranges") }
            subnet = entry["Subnet"].string
        }
        if store.snapshot().networks.values.contains(where: { $0["Name"].string.lowercased() == name.lowercased() }) {
            throw conflict("network already exists: \(name)")
        }
        let id = newID()
        // Docker labels live in this record. Apple accepts only lowercase network
        // label keys (`ResourceLabels`), and testcontainers sends `org.testcontainers.sessionId`.
        try await runtime.createNetwork(
            name: name, internalOnly: q["Internal"].bool, subnet: subnet, labels: ["io.dockair.id": id])
        let record: JSON = [
            "ID": .string(id), "Name": .string(name), "Created": .string(nowString()),
            "Labels": q["Labels"].isEmpty ? [:] : q["Labels"], "Internal": .bool(q["Internal"].bool),
            // DockAir has never started a guest on this native network identity.
            "BridgeUnused": true,
        ]
        do { try store.update { $0.networks[id] = record } } catch {
            do { try await runtime.deleteNetwork(name) } catch {
                throw APIError(500, "State save failed and network \(name) needs manual cleanup: \(error)")
            }
            throw error
        }
        emitNetwork("create", record: record)
        return try Response(
            201,
            json: [
                "Id": .string(id),
                "Warning": "Service DNS starts one 256 MiB helper VM when the network is first used.",
            ])
    }
    func storedNetwork(_ ref: String) throws -> JSON? {
        if ["bridge", "default", "dockair-default"].contains(ref) { return nil }
        let records = store.snapshot().networks.values.filter {
            $0["ID"].string == ref || $0["Name"].string == ref || (ref.count >= 4 && $0["ID"].string.hasPrefix(ref))
        }
        guard !records.isEmpty else { throw missing("network", ref) }
        guard records.count == 1 else { throw conflict("ambiguous network ID") }
        return records[0]
    }

    func networkRoute(_ request: Request, ref: String) async throws -> Response {
        if let network = try await podNetwork(ref) {
            if request.method == "DELETE" {
                try removeEnginePodNetwork(network)
                return Response()
            }
            guard request.method == "GET" else { throw conflict("use compose pod down to remove a project network") }
            return try Response(json: network)
        }
        let record = try storedNetwork(ref)
        let name = record?["Name"].string ?? "default"
        if request.method == "DELETE" {
            guard name != "default", let record else { throw conflict("the default bridge cannot be removed") }
            try await removeNetwork(record)
            return Response()
        }
        if request.method == "GET" {
            guard let native = try await runtime.networks().first(where: { $0["id"].string == name }) else {
                throw missing("network", ref)
            }
            var result = networkObject(native, record: record)
            var members: [String: JSON] = [:]
            let owned = store.snapshot().containers.values
            for native in try await runtime.containers() {
                guard let container = owned.first(where: { $0.runtimeName == native["id"].string }) else { continue }
                for attachment in native["status"]["networks"].array where attachment["network"].string == name {
                    members[container.id] = [
                        "Name": .string(container.name), "EndpointID": .string(container.id),
                        "IPv4Address": attachment["ipv4Address"], "MacAddress": attachment["macAddress"],
                    ]
                }
            }
            result["Containers"] = .object(members)
            return try Response(json: result)
        }
        throw unsupported("network operation \(request.method)")
    }
}

extension Gateway {
    /// Shared by network removal and prune. Apple networks are addressed by
    /// name, so native deletion requires DockAir's ownership label: a network
    /// recreated outside DockAir under the same name keeps running, and only
    /// DockAir's stale record and service DNS helper are removed.
    func removeNetwork(_ record: JSON) async throws {
        let id = record["ID"].string
        let name = record["Name"].string
        if networkInUse(record) { throw conflict("network \(name) is in use") }
        let native = try await runtime.networks().first { $0["id"].string == name }
        if try await nativeNetworkAttachments(record) { throw conflict("network \(name) has attached containers") }
        try await removeServiceDNS(record)
        if let native, native["configuration"]["labels"]["io.dockair.id"].string == id {
            do { try await runtime.deleteNetwork(name) } catch {
                if runtimeError(error).status != 404 { throw error }
            }
        }
        try store.update { $0.networks.removeValue(forKey: id) }
        if record["ServiceDNS"].bool {
            let directory = try serviceDNSDirectory(id)
            try? FileManager.default.removeItem(atPath: directory)
        }
        emitNetwork("destroy", record: record)
    }

    /// Preserve the actor identity at publication; a replay can outlive the network.
    func emitNetwork(_ action: String, record: JSON, containerID: String? = nil) {
        var attributes = record["Labels"]
        attributes["name"] = record["Name"]
        attributes["type"] = "bridge"
        if let containerID { attributes["container"] = .string(containerID) }
        emit("network", action, record["ID"].optionalString ?? record["Id"].string, labels: attributes)
    }

    /// Any DockAir container record, including stopped ones: Apple attaches
    /// networks at creation, so removing one would break a later start.
    func networkInUse(_ record: JSON) -> Bool {
        store.snapshot().containers.values.contains {
            let names = containerNetworkNames($0)
            return names.contains(record["Name"].string) || names.contains(record["ID"].string)
        }
    }

    /// Native attachments, including containers started outside DockAir.
    /// The network's own service DNS helper is removed with it.
    func nativeNetworkAttachments(_ record: JSON) async throws -> Bool {
        let name = record["Name"].string
        let helper = serviceDNSName(record["ID"].string)
        return try await runtime.containers().contains { native in
            native["id"].string != helper
                && (native["status"]["networks"].array + native["configuration"]["networks"].array).contains {
                    $0["network"].string == name
                }
        }
    }
}

func networkIsInternal(_ native: JSON, record: JSON?) -> Bool {
    switch native["configuration"]["mode"].string {
    case "hostOnly": true
    case "nat": false
    default: record?["Internal"].bool ?? false
    }
}

func networkObject(_ native: JSON, record: JSON?) -> JSON {
    [
        "Id": record?["ID"] ?? "dockair-default", "Name": record?["Name"] ?? "bridge",
        "Created": record?["Created"] ?? native["configuration"]["creationDate"], "Scope": "local", "Driver": "bridge",
        "EnableIPv6": false, "Internal": .bool(networkIsInternal(native, record: record)),
        "Attachable": false, "Ingress": false,
        "IPAM": [
            "Driver": "default", "Options": [:],
            "Config": [["Subnet": native["status"]["ipv4Subnet"], "Gateway": native["status"]["ipv4Gateway"]]],
        ],
        "Containers": [:], "Options": [:], "Labels": record?["Labels"] ?? [:],
    ]
}

import Darwin
import Foundation

private let composeProjectLabel = "com.docker.compose.project"

extension Gateway {
    private func ownsEnginePodResource(_ row: JSON) -> Bool {
        guard let enginePodProject else { return false }
        return row["Labels"][composeProjectLabel] == .string(enginePodProject)
    }

    func createEnginePodNetwork(_ body: JSON) async throws -> Response? {
        guard ownsEnginePodResource(body) else { return nil }
        try checkFields(
            body,
            allowed: [
                "Name", "Driver", "Scope", "CheckDuplicate", "EnableIPv4", "EnableIPv6", "Internal", "Attachable",
                "Ingress", "Options", "IPAM", "Labels",
            ])
        try validateTypes(
            body, strings: ["Name", "Driver", "Scope"],
            bools: [
                "CheckDuplicate", "EnableIPv4", "EnableIPv6", "Internal", "Attachable", "Ingress",
            ], maps: ["IPAM"], stringMaps: ["Options", "Labels"])
        let name = body["Name"].string
        try checkName(name)
        try checkName(body["Labels"]["com.docker.compose.network"].string, limit: nil)
        guard !["bridge", "default", "none", "host", "dockair-default"].contains(name.lowercased()) else {
            throw conflict("reserved project network name: " + name)
        }
        let ipam = body["IPAM"]
        try checkFields(ipam, allowed: ["Driver", "Config", "Options"])
        try validateTypes(ipam, strings: ["Driver"], arrays: ["Config"], stringMaps: ["Options"])
        guard ["", "bridge"].contains(body["Driver"].string), ["", "local"].contains(body["Scope"].string),
            body["EnableIPv4"] != false, !body["EnableIPv6"].bool, !body["Internal"].bool,
            !body["Attachable"].bool, !body["Ingress"].bool, body["Options"].isEmpty,
            ["", "default"].contains(ipam["Driver"].string), ipam["Config"].isEmpty, ipam["Options"].isEmpty
        else { throw unsupported("Compose pod network driver options, isolation or custom IPAM") }

        let snapshot = store.snapshot()
        let folded = name.lowercased()
        guard !snapshot.networks.values.contains(where: { $0["Name"].string.lowercased() == folded }),
            try await !podNetworkObjects().contains(where: { $0["Name"].string.lowercased() == folded }),
            try await !runtime.networks().contains(where: { $0["id"].string.lowercased() == folded })
        else { throw conflict("network already exists: " + name) }
        let id = newID()
        let network: JSON = [
            "Id": .string(id), "Name": .string(name), "Driver": "bridge", "Scope": "local",
            "Created": .string(nowString()),
            "EnableIPv4": true, "EnableIPv6": false, "Internal": false, "Attachable": false, "Ingress": false,
            "Labels": body["Labels"], "Options": [:], "Containers": [:],
            "IPAM": ["Driver": "default", "Options": [:], "Config": []],
        ]
        try store.update { $0.enginePodNetworks[id] = network }
        emitNetwork("create", record: network)
        return try Response(201, json: ["Id": .string(id), "Warning": ""])
    }

    func enginePodNetworkInUse(_ row: JSON, snapshot: Snapshot) -> Bool {
        !row["Containers"].object.isEmpty
            || snapshot.enginePodContainers.values.contains { receipt in
                receipt["project"] == row["Labels"][composeProjectLabel]
                    && receipt["member"]["networkAttachments"].array.contains { $0["name"] == row["Name"] }
            }
    }

    func removeEnginePodNetwork(_ row: JSON) throws {
        let id = row["Id"].string
        let snapshot = store.snapshot()
        guard let stored = snapshot.enginePodNetworks[id], ownsEnginePodResource(stored) else {
            throw conflict("use compose pod down to remove a project network")
        }
        guard !enginePodNetworkInUse(row, snapshot: snapshot) else {
            throw conflict("project network has active endpoints: " + row["Name"].string)
        }
        try store.update { $0.enginePodNetworks.removeValue(forKey: id) }
        emitNetwork("destroy", record: stored)
    }

    func createEnginePodVolume(_ body: JSON) throws -> Response? {
        guard ownsEnginePodResource(body), let project = enginePodProject else { return nil }
        try ComposePodPlan.validateProjectName(project)
        let name = body["Name"].string
        try checkName(name, limit: enginePodVolumeNameLimit)
        try checkName(body["Labels"]["com.docker.compose.volume"].string, limit: nil)
        guard ["", "local"].contains(body["Driver"].string), body["DriverOpts"].isEmpty else {
            throw unsupported("Compose pod volume driver options")
        }
        let snapshot = store.snapshot()
        if let existing = snapshot.enginePodVolumes[name] {
            guard ownsEnginePodResource(existing),
                existing["Labels"]["com.docker.compose.volume"] == body["Labels"]["com.docker.compose.volume"],
                existing["DockAirDeleting"] != true
            else { throw conflict("volume name is already in use: " + name) }
            return try Response(201, json: publicEnginePodVolume(existing))
        }
        let folded = name.lowercased()
        guard !snapshot.volumes.keys.contains(where: { $0.lowercased() == folded }),
            !snapshot.enginePodVolumes.keys.contains(where: { $0.lowercased() == folded })
        else { throw conflict("volume name is already in use: " + name) }
        let state = store.directory + "/pods/" + project
        let mountpoint = state + "/volumes/" + name + ".ext4"
        var info = stat()
        guard lstat(mountpoint, &info) < 0, errno == ENOENT else {
            throw conflict("existing pod data has no Engine volume receipt: " + name)
        }
        let ledger = open(state + "/volumes.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if ledger >= 0 {
            let handle = FileHandle(fileDescriptor: ledger, closeOnDealloc: true)
            guard fstat(ledger, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                let data = try handle.readToEnd(), case .object(let entries) = try JSON.decode(data),
                entries[name] == nil
            else { throw conflict("project volume ledger cannot grant a new receipt for " + name) }
        } else if errno != ENOENT {
            throw conflict("could not read the pod volume ledger for " + name)
        }
        let volume: JSON = [
            "Name": .string(name), "Driver": "local", "Scope": "local", "CreatedAt": .string(nowString()),
            "Labels": body["Labels"], "Options": [:],
            "Mountpoint": .string(mountpoint),
        ]
        try store.update { $0.enginePodVolumes[name] = volume }
        emitVolumeEvent("create", volume: volume)
        return try Response(201, json: volume)
    }

    func publicEnginePodVolume(_ volume: JSON) -> JSON {
        .object(volume.object.filter { $0.key != "DockAirDeleting" && $0.key != "Anonymous" })
    }

    func enginePodVolumeRoute(_ request: Request, name: String) async throws -> Response? {
        guard let volume = store.snapshot().enginePodVolumes[name] else { return nil }
        switch request.method {
        case "GET": return try Response(json: publicEnginePodVolume(volume))
        case "DELETE":
            try await removeEnginePodVolume(volume)
            return Response()
        default: throw unsupported("project volume operation " + request.method)
        }
    }

    func removeEnginePodVolume(_ volume: JSON, deferAttached: Bool = false) async throws {
        let name = volume["Name"].string
        guard let project = enginePodProject, ownsEnginePodResource(volume) else {
            throw conflict("project volume belongs to a different gateway project")
        }
        try ComposePodPlan.validateProjectName(project)
        try checkName(name, limit: enginePodVolumeNameLimit)
        let snapshot = store.snapshot()
        guard let current = snapshot.enginePodVolumes[name], current == volume else {
            throw conflict("project volume changed before removal: " + name)
        }
        guard !snapshot.enginePodVolumeNamesInUse.contains(name) else { throw conflict("volume is in use: " + name) }
        // If the gateway exits between unlink and metadata commit, a later DELETE can finish without
        // another container attaching a freshly-created disk under the old identity.
        try store.update { $0.enginePodVolumes[name]?["DockAirDeleting"] = true }
        let process = try await ProcessRunner(binary: "python3").run([
            "-B", try podHelperPath(), "remove-volume", "--state-dir", store.directory + "/pods/" + project,
            "--volume", name,
        ])
        // A stopped follower can release its last Docker reference before its owner's VM
        // releases the disk device. Continue other project operations until the device detaches.
        if deferAttached && process.code == 75 { return }
        guard process.code == 0 else {
            throw conflict(
                "could not remove owned pod volume \(name): "
                    + String(decoding: process.stderr.suffix(1024), as: UTF8.self))
        }
        try store.update { $0.enginePodVolumes.removeValue(forKey: name) }
        emitVolumeEvent("destroy", volume: volume)
    }
}

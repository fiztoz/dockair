import Darwin
import Foundation

extension Gateway {
    func enginePodRunning(_ project: String) async throws -> Bool {
        var info = stat()
        if lstat(store.directory + "/pods/" + project + "/state.json", &info) == -1 && errno == ENOENT { return false }
        let view = try await enginePodHost("status", project: project, args: [])
        guard ["running", "stopped"].contains(view["state"].string) else {
            throw conflict("could not establish the project VM state")
        }
        return view["state"] == "running"
    }

    func createEnginePodMember(_ request: Request, config: JSON) async throws -> Response? {
        guard let project = enginePodProject, config["Labels"]["com.docker.compose.project"] == .string(project) else {
            return nil
        }
        try await resumeEnginePodCleanup(project)
        let name = request.value("name")
        let service = config["Labels"]["com.docker.compose.service"].string
        let canonical = project + "-" + service + "-1"
        let snapshot = store.snapshot()
        guard !snapshot.containers.values.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }),
            try await podMember(name) == nil
        else { throw conflict("container name is already in use: " + name) }
        let existing = snapshot.enginePodContainers.filter { $0.value["project"] == .string(project) }
        var predecessor: JSON?
        var enrollmentView: JSON?
        var ownerReplacement = false
        var followers: [String: String] = [:]
        var replacementGeneration: JSON = .null
        var liveBindGeneration: String?
        var canRunHealthChecks = true
        if !existing.isEmpty,
            FileManager.default.fileExists(atPath: store.directory + "/pods/" + project + "/state.json")
        {
            let view = try await enginePodHost("status", project: project, args: [])
            canRunHealthChecks = view["state"] != "running" || view["supportsHealthChecks"].bool
            if view["state"] == "running" && !view["supportsMemberSecurityOptions"].bool,
                !config["HostConfig"]["CapAdd"].strings.isEmpty || !config["HostConfig"]["SecurityOpt"].strings.isEmpty
            {
                throw conflict("the running pod supervisor cannot apply debugger process options")
            }
            if view["state"] == "running" && view["engineContainerIDs"][service] == .null {
                enrollmentView = view
            } else if view["state"] != "stopped" {
                let current = view["engineContainerIDs"][service].string
                guard view["state"] == "running",
                    let old = existing[current], old["service"] == .string(service), !old["removingFollower"].bool,
                    !existing.values.contains(where: {
                        $0["service"] == old["service"] && !$0["removed"].bool && $0["id"] != old["id"]
                    })
                else { throw conflict("bring this project down before changing its running LinuxPod topology") }
                ownerReplacement = old["member"]["namespaceOwner"] == old["service"]
                if ownerReplacement {
                    followers = try replacementFollowers(
                        owner: service, view: view, receipts: existing,
                        selectedToStop: Set(request.query["dockair-recreate-follower"] ?? []))
                    enrollmentView = view
                } else if !view["replaceableFollowers"].strings.contains(service) {
                    throw conflict("this running project cannot replace the namespace follower")
                }
                if name == canonical {
                    guard old["removed"].bool else { throw conflict("previous container is still present") }
                } else {
                    guard !old["removed"].bool, name == current.prefix(12) + "_" + canonical,
                        [service + "-1", canonical].contains(config["Labels"]["com.docker.compose.replace"].string)
                    else { throw unsupported("unexpected Compose replacement container name or label") }
                }
                predecessor = old
                replacementGeneration = view["generation"]
                if view["liveBindOwners"].strings.contains(old["member"]["namespaceOwner"].string) {
                    liveBindGeneration = view["generation"].optionalString
                }
            }
        }
        if predecessor == nil {
            guard name == canonical else { throw unsupported("custom or scaled pod container names") }
            guard existing.values.filter({ !$0["removed"].bool }).count < 32 else {
                throw unsupported("more than 32 members in a project pod")
            }
            guard !existing.values.contains(where: { $0["service"] == .string(service) }) else {
                throw conflict("finish removing the previous project generation before recreating " + service)
            }
        }
        let image = try await runtime.image(config["Image"].string)
        let platform = request.value("platform")
        guard let variant = imageVariant(image, platform: platform.isEmpty ? "linux/arm64" : platform),
            variantPlatform(variant) == "linux/arm64"
        else { throw missing("ARM64 image", config["Image"].string) }
        let stagedOwners = Set(
            existing.values.compactMap { receipt -> String? in
                guard receipt["replaces"] != .null, receipt["member"]["namespaceOwner"] == receipt["service"] else {
                    return nil
                }
                return receipt["service"].string
            })
        var owners = [String: String]()
        var ownerIDs = [String: String]()
        for (id, receipt) in existing where !receipt["removed"].bool && !receipt["removingFollower"].bool {
            let member = receipt["member"]
            let ownsCohort =
                predecessor != nil && receipt["ownerFollowers"][service] == predecessor?["id"]
                && receipt["name"].string == project + "-" + member["name"].string + "-1"
                && existing[receipt["replaces"].string]?["removed"] == true
            if member["name"] == member["namespaceOwner"]
                && (!stagedOwners.contains(member["name"].string) || ownsCohort)
            {
                owners[id] = member["name"].string
                owners[receipt["name"].string] = member["name"].string
                ownerIDs[member["name"].string] = id
            }
        }
        let id = newID()
        let definition = try EnginePodMember(
            configuration: config, containerName: name, containerID: id, project: project,
            imageConfig: variant["config"]["config"],
            platform: platform, networks: snapshot.enginePodNetworks, volumes: snapshot.enginePodVolumes,
            namespaceOwners: owners, inheritedAnonymous: enginePodInheritedVolumes(config, predecessor: predecessor),
            externalDirectory: store.enginePodExternalDirectory)
        guard canRunHealthChecks || HealthOptions(definition.configuration) == nil else {
            throw conflict("restart this project with a supervisor that supports Docker health checks")
        }
        let now = Date()
        var receipt: JSON = [
            "id": .string(id), "project": .string(project), "service": .string(service), "name": .string(name),
            "member": definition.member, "networkKeys": .strings(definition.networkKeys),
            "anonymous": .strings(definition.anonymousVolumeNames), "configuration": definition.configuration,
            "created": .integer(Int64(now.timeIntervalSince1970)),
            "imageID": image["configuration"]["descriptor"]["digest"], "pinned": true,
        ]
        let namespace = definition.member["namespaceOwner"].string
        if namespace != service, let ownerID = ownerIDs[namespace] {
            receipt["boundOwnerID"] = .string(ownerID)
            receipt["configuration"]["HostConfig"]["NetworkMode"] = .string("container:" + ownerID)
        }
        if let predecessor {
            receipt["replaces"] = predecessor["id"]
            if ownerReplacement {
                if !followers.isEmpty { receipt["ownerFollowers"] = .strings(followers) }
                guard definition.member["namespaceOwner"] == .string(service) else {
                    throw conflict("a replacement owner must keep its independent namespace")
                }
            } else {
                let bindings = try replacementDirectoryIdentities(
                    definition.member, previous: predecessor["member"], canAddBinds: liveBindGeneration != nil)
                if !bindings.isEmpty, let liveBindGeneration {
                    receipt["liveBindIdentities"] = .object(bindings)
                    receipt["liveBindGeneration"] = .string(liveBindGeneration)
                }
            }
        }
        if let enrollmentView {
            receipt["enrollment"] = try enginePodEnrollment(
                definition, view: enrollmentView, existing: existing, networks: snapshot.enginePodNetworks,
                replacingOwner: ownerReplacement)
        } else if let predecessor, let bound = receipt["boundOwnerID"].optionalString,
            let oldOwner = predecessor["boundOwnerID"].optionalString, bound != oldOwner
        {
            // This container is explicitly installed on the replacement owner's VM. It can be
            // detached individually even when its predecessor was present at the first boot.
            receipt["enrollment"] = ["generation": replacementGeneration, "ownerID": .string(bound)]
        } else if let predecessor, predecessor["enrollment"] != .null {
            receipt["enrollment"] = predecessor["enrollment"]
            if let bound = receipt["boundOwnerID"].optionalString {
                receipt["enrollment"]["ownerID"] = .string(bound)
            }
        }
        let task = enginePodImageTask(receipt)
        // Until the successful create transaction publishes its receipt, the next mutation can
        // reclaim the staging image, including after interruption of the helper or gateway.
        try store.update { $0.enginePodImageTasks[id] = task }
        do {
            let pin = try await enginePodHost("prepare-engine-image", project: project, args: enginePodImageArgs(task))
            guard pin["imageID"] == receipt["imageID"] && !pin["manifest"].string.isEmpty else {
                throw conflict("pod image preparation returned an unexpected identity")
            }
            if definition.member["mounts"].array.contains(where: { $0["externalDirectory"] != .null }) {
                let root = store.directory + "/engine-images/" + project + "/" + id + "/root.ext4"
                receipt["member"] = try await Task.detached { [store] in
                    try store.prepareEnginePodMounts(definition.member, pinnedRoot: root)
                }.value
            }
            try store.update { state in
                for mount in receipt["member"]["mounts"].array where mount["externalDirectory"] != .null {
                    let name = mount["source"].string
                    state.undecidedVolumes.remove(name)
                    state.pristineVolumes.remove(name)
                }
                for (target, volume) in definition.anonymousVolumeNames {
                    if predecessor?["anonymous"][target] == .string(volume),
                        state.enginePodVolumes[volume]?["Anonymous"] == true
                    {
                        continue
                    }
                    guard state.volumes[volume] == nil, state.enginePodVolumes[volume] == nil else {
                        throw conflict("anonymous volume name is in use")
                    }
                    state.enginePodVolumes[volume] = [
                        "Name": .string(volume), "Driver": "local", "Scope": "local", "Options": [:],
                        "Mountpoint": .string(store.directory + "/pods/" + project + "/volumes/" + volume + ".ext4"),
                        "CreatedAt": .string(now.ISO8601Format()), "Anonymous": true,
                        "Labels": ["com.docker.compose.project": .string(project), anonymousVolumeLabel: ""],
                    ]
                }
                state.enginePodContainers[id] = receipt
                for oldFollower in followers.values
                where state.enginePodContainers[oldFollower]?["boundOwnerID"].optionalString == nil {
                    state.enginePodContainers[oldFollower]?["boundOwnerID"] = predecessor?["id"] ?? .null
                }
                state.enginePodImageTasks.removeValue(forKey: id)
            }
        } catch {
            try await resumeEnginePodCleanup(project)
            throw error
        }
        emit("container", "create", id, labels: config["Labels"])
        return try Response(201, json: ["Id": .string(id), "Warnings": []])
    }

    private func replacementDirectoryIdentities(_ member: JSON, previous: JSON, canAddBinds: Bool) throws -> [String:
        JSON]
    {
        let old = previous["mounts"].array
        let mounts = member["mounts"].array
        guard member["namespaceOwner"] == previous["namespaceOwner"], old.allSatisfy(mounts.contains) else {
            throw conflict("bring the project down before changing a follower's namespace or existing mounts")
        }
        func canonicalSource(_ mount: JSON) throws -> String {
            guard let path = realpath(mount["source"].string, nil) else {
                throw conflict("bind directory is unavailable")
            }
            defer { free(path) }
            return String(cString: path)
        }
        var identities = [String: JSON]()
        for added in mounts where !old.contains(added) {
            let target = added["destination"].string.split(separator: "/").first
            guard canAddBinds, added["type"] == "bind", let target, !["dev", "proc", "sys"].contains(String(target))
            else {
                throw conflict("this running workspace can only add directory binds on a VM with live bind support")
            }
            let source = try canonicalSource(added)
            if !added["readOnly"].bool {
                for grant in old where grant["type"] == "bind" && grant["readOnly"].bool {
                    let path = try canonicalSource(grant)
                    guard path != "/", source != "/", source != path, !source.hasPrefix(path + "/"),
                        !path.hasPrefix(source + "/")
                    else { throw conflict("a new writable bind overlaps an existing read-only host directory") }
                }
            }
            var info = stat()
            let fd = open(source, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
            guard fd >= 0 else { throw conflict("could not open the new bind directory") }
            defer { close(fd) }
            guard fstat(fd, &info) == 0 else { throw conflict("could not identify the new bind directory") }
            identities[added["destination"].string] = enginePodDirectoryIdentity(info)
        }
        return identities
    }

    private func enginePodEnrollment(
        _ definition: EnginePodMember, view: JSON, existing: [String: JSON], networks: [String: JSON],
        replacingOwner: Bool
    ) throws -> JSON {
        let member = definition.member
        let owner = member["namespaceOwner"].string
        let live = view["engineContainerIDs"].stringMap
        let generation = view["generation"].string
        guard generation.utf8.count == 24,
            generation.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
            replacingOwner || member["labels"]["com.docker.compose.replace"] == .null
        else { throw conflict("cannot add a service to this project generation") }
        if owner == definition.service {
            let ids = view["engineNetworkIDs"].stringMap
            guard view["supportsOwnerEnrollment"].bool,
                definition.networkKeys.allSatisfy({ name, key in
                    guard let id = ids[name], let network = networks[id] else { return false }
                    return network["Id"] == .string(id) && network["Name"] == .string(name)
                        && network["Labels"]["com.docker.compose.network"] == .string(key)
                        && (view["projectNetworkKeys"] == .null || view["projectNetworkKeys"][name] == .string(key))
                })
            else {
                throw conflict(
                    "a new owner VM needs a running project network and a supervisor that supports enrollment")
            }
            var reservedDisks = Set<String>()
            for entry in existing.values where entry["member"]["namespaceOwner"] != .string(owner) {
                for mount in entry["member"]["mounts"].array {
                    if mount["type"] == "volume" && mount["externalDirectory"] == .null {
                        reservedDisks.insert(mount["source"].string)
                    }
                }
            }
            guard
                !member["mounts"].array.contains(where: {
                    $0["type"] == "volume" && $0["externalDirectory"] == .null
                        && reservedDisks.contains($0["source"].string)
                })
            else { throw conflict("a project volume is attached to another VM") }
            return ["kind": "owner", "generation": view["generation"]]
        }
        guard let ownerID = live[owner], let provider = existing[ownerID],
            !provider["removed"].bool, provider["id"] == .string(ownerID), provider["service"] == .string(owner),
            provider["member"]["namespaceOwner"] == .string(owner), view["enrollableOwners"].strings.contains(owner)
        else { throw conflict("this running project cannot enroll a follower on the requested namespace owner") }
        let grants = live.compactMap { service, id -> JSON? in
            guard let row = existing[id], !row["removed"].bool, row["service"] == .string(service),
                row["member"]["namespaceOwner"] == .string(owner)
            else { return nil }
            return row["member"]
        }.flatMap { $0["mounts"].array }
        for mount in member["mounts"].array {
            guard mount["type"] == "bind", let first = mount["destination"].string.split(separator: "/").first,
                !["dev", "proc", "sys"].contains(String(first)),
                grants.contains(where: {
                    $0["type"] == "bind" && $0["source"] == mount["source"]
                        && (mount["readOnly"].bool || !$0["readOnly"].bool)
                })
            else {
                throw conflict("a new follower can only reuse directory shares already granted to its namespace owner")
            }
        }
        return ["generation": view["generation"], "ownerID": .string(ownerID)]
    }

    // Compose explicitly names inherited anonymous volumes in a recreate request. A fresh anonymous
    // mount (including --renew-anon-volumes) must receive a new disk and cannot use a live slot.
    private func enginePodInheritedVolumes(_ config: JSON, predecessor: JSON?) -> [String: String] {
        guard let old = predecessor else { return [:] }
        let host = config["HostConfig"]
        var sources = [String: String]()
        for mount in host["Mounts"].array where mount["Type"] == "volume" {
            sources[mount["Target"].string] = mount["Source"].string
        }
        for bind in host["Binds"].strings {
            let parts = bind.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count >= 2 { sources[String(parts[1])] = String(parts[0]) }
        }
        return old["anonymous"].stringMap.filter { sources[$0.key] == $0.value }
    }

    /// Submit an entire create phase on first start. Only the requested member's process is then started.
    private func enginePodPlan(project: String, including selectedIDs: Set<String>? = nil, liveView: JSON = .null)
        throws -> JSON
    {
        let snapshot = store.snapshot()
        let receipts = snapshot.enginePodContainers.values.filter {
            $0["project"] == .string(project) && (selectedIDs?.contains($0["id"].string) ?? !$0["removed"].bool)
        }
        if let selectedIDs, receipts.count != selectedIDs.count {
            throw conflict("the live project contains an unrecognized Engine identity")
        }
        let sorted = receipts.sorted {
            let a = $0["member"]
            let b = $1["member"]
            let aOwns = a["name"] == a["namespaceOwner"]
            let bOwns = b["name"] == b["namespaceOwner"]
            return aOwns == bOwns ? a["name"].string < b["name"].string : aOwns
        }
        var ids = [String: JSON]()
        // Keep a boot bridge available even after its last endpoint leaves. The
        // immutable ID and Compose key also fence a later same-name network.
        var keys = liveView["projectNetworkKeys"].stringMap
        var networks = keys.isEmpty ? [:] : liveView["engineNetworkIDs"].stringMap
        guard Set(keys.keys) == Set(networks.keys) else {
            throw conflict("the project's boot network identities changed")
        }
        for receipt in sorted {
            guard ids[receipt["service"].string] == nil else {
                throw conflict("remove the previous container before starting its replacement")
            }
            if liveView == .null, let bound = receipt["boundOwnerID"].optionalString,
                ids[receipt["member"]["namespaceOwner"].string]?["id"] != .string(bound)
            {
                throw conflict("recreate the follower before starting a project with a different namespace owner")
            }
            var identity: JSON = ["id": receipt["id"], "imageID": receipt["imageID"]]
            if receipt["pinned"].bool { identity["pinned"] = true }
            ids[receipt["service"].string] = identity
            for (name, key) in receipt["networkKeys"].stringMap {
                guard
                    let net = snapshot.enginePodNetworks.values.first(where: {
                        $0["Name"] == .string(name) && $0["Labels"]["com.docker.compose.project"] == .string(project)
                    })
                else { throw conflict("missing project network: " + name) }
                if liveView["projectNetworkKeys"] != .null {
                    guard networks[name] == net["Id"].string, keys[name] == key else {
                        throw conflict("the requested endpoint belongs to a different project network: " + name)
                    }
                }
                networks[name] = net["Id"].string
                keys[name] = key
            }
        }
        return [
            "id": .string(project), "members": .array(sorted.map { $0["member"] }),
            "engineContainerIDs": .object(ids), "engineNetworkIDs": .strings(networks),
            "projectNetworks": .strings(networks.keys.sorted()), "projectNetworkKeys": .strings(keys),
        ]
    }

    @discardableResult private func enginePodHost(
        _ action: String, project: String, args: [String], input: JSON? = nil,
        timeout: Duration = .seconds(100)
    ) async throws -> JSON {
        var env = ProcessInfo.processInfo.environment
        if let logCollector { env["DOCKAIR_POD_DOCKAIR"] = logCollector }
        let runner = ProcessRunner(binary: "python3", environment: env)
        let file = input == nil ? nil : tmpfile()
        defer { if let file { fclose(file) } }
        var payload: FileHandle?
        if let input {
            guard let file else { throw POSIXError(.EIO) }
            let handle = FileHandle(fileDescriptor: fileno(file), closeOnDealloc: false)
            try handle.write(contentsOf: input.data())
            try handle.seek(toOffset: 0)
            payload = handle
        }
        let result = try await runner.run(
            ["-B", try podHelperPath(), action, "--state-dir", store.directory + "/pods/" + project] + args,
            timeout: timeout, stdin: payload)
        guard result.code == 0 else {
            throw conflict(
                "Compose pod " + action + " failed: " + String(decoding: result.stderr.suffix(1600), as: UTF8.self))
        }
        return try JSON.decode(result.stdout)
    }

    func enginePodLifecycle(_ request: Request, parts: [String]) async throws -> Response? {
        let deleting = parts.count == 2 && request.method == "DELETE"
        let action = deleting ? "remove" : (parts.count == 3 ? parts[2] : "")
        guard deleting || (request.method == "POST" && ["start", "stop", "restart", "rename"].contains(action)) else {
            return nil
        }
        if let project = enginePodProject, let task = store.snapshot().enginePodImageTasks[parts[1]],
            task["project"] == .string(project)
        {
            try await resumeEnginePodCleanup(project)
        }
        guard !store.snapshot().enginePodContainers.isEmpty,
            let pod = try await podMember(parts[1]), let receipt = store.snapshot().enginePodContainers[pod.id]
        else { return nil }
        guard enginePodProject == pod.project else {
            throw conflict("enable this project's Engine pod backend to manage it")
        }
        try await resumeEnginePodCleanup(pod.project)
        let selector = ["--service", pod.service, "--engine-id", pod.id]
        // Discovery tolerates an unavailable supervisor. Destructive operations must instead
        // prove the worker is stopped or speak to the supervisor holding this exact identity.
        let statePath = store.directory + "/pods/" + pod.project
        var info = stat()
        var view: JSON
        let previous = receipt["replaces"].string
        guard deleting || action == "stop" || !receipt["removingFollower"].bool else {
            throw conflict("the service is being removed")
        }
        if lstat(statePath, &info) == -1 && errno == ENOENT {
            view = ["state": "stopped"]
        } else {
            let exact = previous.isEmpty && receipt["enrollment"] == .null && receipt["staleRemoval"] == .null
            view = try await enginePodHost("status", project: pod.project, args: exact ? selector : [])
        }
        guard ["running", "stopped"].contains(view["state"].string) else {
            throw conflict("could not establish the project VM state")
        }
        let live = view["state"] == "running"
        if action == "rename" {
            return try await renameEnginePodCandidate(request, pod: pod, previous: previous, view: view)
        }
        if deleting, previous.isEmpty, live {
            let receipts = store.snapshot().enginePodContainers
            let owner = receipt["member"]["namespaceOwner"].string
            var removal = receipt["staleRemoval"]
            if removal == .null, let retired = view["staleFollowerOwners"][pod.service].optionalString,
                receipt["boundOwnerID"] == .string(retired), view["engineContainerIDs"][pod.service] == .string(pod.id),
                let current = view["engineContainerIDs"][owner].optionalString, current != retired,
                !receipts.values.contains(where: { $0["replaces"] == .string(pod.id) && !$0["removed"].bool })
            {
                removal = [
                    "generation": view["generation"], "ownerID": .string(retired), "currentOwnerID": .string(current),
                ]
                try store.update {
                    $0.enginePodContainers[pod.id]?["staleRemoval"] = removal
                    $0.enginePodContainers[pod.id]?["removingFollower"] = true
                }
            }
            if removal != .null {
                guard view["generation"] == removal["generation"],
                    view["engineContainerIDs"][owner] == removal["currentOwnerID"]
                else { throw conflict("the namespace owner changed during follower removal") }
                view = try await enginePodHost(
                    "remove-follower", project: pod.project, args: enrollmentSelector(pod, enrollment: removal))
                guard view["generation"] == removal["generation"],
                    view["engineContainerIDs"][owner] == removal["currentOwnerID"],
                    view["engineContainerIDs"][pod.service] == .null
                else { throw conflict("the host did not confirm removal of the retired namespace follower") }
                try await removeEnginePodMember(
                    pod, receipt: receipt, view: view, retire: false, volumes: request.flag("v"))
                return Response()
            }
        }
        if ["start", "restart"].contains(action), let owner = receipt["boundOwnerID"].optionalString {
            let receipts = store.snapshot().enginePodContainers
            guard let provider = receipts[owner], !provider["removed"].bool,
                provider["project"] == receipt["project"], provider["service"] == receipt["member"]["namespaceOwner"],
                !live || view["engineContainerIDs"][provider["service"].string] == .string(owner),
                !receipts.values.contains(where: {
                    $0["replaces"] == .string(owner) && !$0["removed"].bool
                        && $0["ownerFollowers"][pod.service] == .string(pod.id)
                })
            else { throw conflict("recreate this follower against its current network namespace owner") }
        }
        if !previous.isEmpty {
            let identity = view["engineContainerIDs"][pod.service].string
            guard !live || [previous, pod.id].contains(identity) else {
                throw conflict("the service's registered container identity changed")
            }
            if !live || identity == previous {
                if action == "stop" { return Response(304) }
                if deleting {
                    try await removeEnginePodMember(
                        pod, receipt: receipt, view: view, retire: false, volumes: request.flag("v"))
                    return Response()
                }
                guard store.snapshot().enginePodContainers[previous]?["removed"] == true,
                    receipt["name"].string == pod.project + "-" + pod.service + "-1"
                else { throw conflict("remove the previous container and rename the replacement before starting") }
                if live {
                    let independent = receipt["enrollment"]["kind"] == "owner"
                    var args = selector + ["--previous-engine-id", previous]
                    if independent {
                        guard view["generation"] == receipt["enrollment"]["generation"]
                        else { throw conflict("the owner is no longer replaceable in this project generation") }
                        _ = try replacementFollowers(
                            owner: pod.service, view: view, receipts: store.snapshot().enginePodContainers,
                            candidate: receipt)
                        args += ["--generation", view["generation"].string]
                    }
                    let currentIDs = Set(view["engineContainerIDs"].stringMap.values)
                    let plan = try enginePodPlan(
                        project: pod.project, including: currentIDs.subtracting([previous]).union([pod.id]),
                        liveView: view)
                    view = try await enginePodHost(
                        independent ? "replace-owner" : "replace-follower", project: pod.project, args: args,
                        input: plan, timeout: .seconds(600))
                    guard !independent || view["generation"] == receipt["enrollment"]["generation"] else {
                        throw conflict("the host did not confirm the replacement container identity")
                    }
                } else {
                    try await enginePodHost(
                        "up", project: pod.project, args: [], input: enginePodPlan(project: pod.project),
                        timeout: .seconds(600))
                    view = try await enginePodHost("status", project: pod.project, args: selector)
                }
            }
            // The durable host identity also reconciles a lost replacement reply on retry.
            guard view["state"] == "running", view["engineContainerIDs"][pod.service] == .string(pod.id) else {
                throw conflict("the host did not confirm the replacement container identity")
            }
            if receipt["enrollment"] != .null {
                view = try await enginePodEnrollmentView(pod, receipt: receipt, view: view, action: action)
            }
            try store.update {
                $0.enginePodContainers[pod.id]?["replaces"] = .null
                $0.enginePodContainers[pod.id]?["ownerFollowers"] = .null
                if let old = $0.enginePodContainers.removeValue(forKey: previous) {
                    if old["pinned"].bool { $0.enginePodImageTasks[previous] = enginePodImageTask(old) }
                    if old["deleteAnonymous"].bool {
                        let inUse = $0.enginePodVolumeNamesInUse
                        for name in old["anonymous"].stringMap.values where !inUse.contains(name) {
                            $0.enginePodVolumes[name]?["DockAirDeleting"] = true
                        }
                    }
                }
            }
            try await resumeEnginePodCleanup(pod.project)
        }
        if previous.isEmpty, view["state"] == "running", receipt["enrollment"] != .null {
            view = try await enginePodEnrollmentView(pod, receipt: receipt, view: view, action: action)
            if deleting && view["engineContainerIDs"][pod.service] == .null {
                if receipt["removingFollower"].bool { view = try await detachEnginePodMember(pod, receipt: receipt) }
                try await removeEnginePodMember(
                    pod, receipt: receipt, view: view, retire: false, volumes: request.flag("v"))
                return Response()
            }
        }
        let dynamic =
            receipt["enrollment"] != .null
            && (view["addedFollowers"].strings.contains(pod.service)
                || view["addedOwners"].strings.contains(pod.service))
        let workerRunning = view["state"] == "running"
        let healthEnabled = HealthOptions(receipt["configuration"]) != nil
        if workerRunning && healthEnabled && ["start", "restart"].contains(action) && !view["supportsHealthChecks"].bool
        {
            throw conflict("restart this project with a supervisor that supports Docker health checks")
        }
        let running = workerRunning && ["running", "restarting"].contains(view["members"][pod.service]["state"].string)
        if action == "start" && running || action == "stop" && !running { return Response(304) }
        let seconds = try stopTimeout(request, config: receipt["configuration"])
        if action == "remove" && running && !request.flag("force") {
            throw conflict("cannot remove a running container")
        }
        if deleting,
            store.snapshot().enginePodContainers.values.contains(where: {
                $0["project"] == .string(pod.project) && $0["id"] != .string(pod.id) && !$0["removed"].bool
                    && $0["service"] != .string(pod.service)
                    && $0["member"]["namespaceOwner"] == .string(pod.service)
            })
        {
            let receipts = store.snapshot().enginePodContainers
            guard let next = receipts.values.first(where: { $0["replaces"] == .string(pod.id) && !$0["removed"].bool }),
                live, view["generation"] == next["enrollment"]["generation"],
                !next["ownerFollowers"].stringMap.isEmpty
            else { throw conflict("another project member uses this container's network namespace") }
            _ = try replacementFollowers(owner: pod.service, view: view, receipts: receipts, candidate: next)
        }
        if running {
            if podHealthIDs.contains(pod.id) { healthTasks.removeValue(forKey: pod.id)?.cancel() }
            var options = selector + ["--timeout", String(action == "remove" ? 0 : seconds)]
            if !request.value("signal").isEmpty { options += ["--signal", request.value("signal")] }
            try await enginePodHost(
                "stop-member", project: pod.project, args: options, timeout: .seconds(Int(seconds) + 40))
            emit("container", "stop", pod.id, labels: pod.record.eventAttributes)
        }
        if deleting {
            let replacing = store.snapshot().enginePodContainers.values.contains {
                $0["project"] == .string(pod.project) && $0["replaces"] == .string(pod.id) && !$0["removed"].bool
            }
            let another = store.snapshot().enginePodContainers.values.contains {
                $0["project"] == .string(pod.project) && $0["id"] != receipt["id"] && !$0["removed"].bool
            }
            if dynamic && !replacing && another {
                try store.update { $0.enginePodContainers[pod.id]?["removingFollower"] = true }
                view = try await detachEnginePodMember(pod, receipt: receipt)
            }
            try await removeEnginePodMember(
                pod, receipt: receipt, view: view, retire: workerRunning && (!dynamic || replacing),
                volumes: request.flag("v"))
        } else if action != "stop" {
            if !workerRunning {
                view = try await enginePodHost(
                    "up", project: pod.project, args: [], input: enginePodPlan(project: pod.project),
                    timeout: .seconds(600))
                guard !healthEnabled || view["supportsHealthChecks"].bool else {
                    throw conflict("start this project with a supervisor that supports Docker health checks")
                }
            }
            try await enginePodHost("start-member", project: pod.project, args: selector)
            try store.update { $0.enginePodContainers[pod.id]?["started"] = true }
            if healthEnabled { _ = try? await podMembers() }
            emit("container", "start", pod.id, labels: pod.record.eventAttributes)
        }
        return Response()
    }

    /// Docker create pins the image and records its owner. Register it without starting its
    /// entrypoint on first start. The host's durable identity settles an interrupted registration.
    private func enginePodEnrollmentView(_ pod: PodGatewayMember, receipt: JSON, view: JSON, action: String)
        async throws -> JSON
    {
        let enrollment = receipt["enrollment"]
        let owner = receipt["member"]["namespaceOwner"].string
        let identity = view["engineContainerIDs"][pod.service]
        let independent = enrollment["kind"] == "owner"
        let enrolledKey = independent ? "addedOwners" : "addedFollowers"
        let stale = view["staleFollowers"].strings.contains(pod.service) && identity == .string(pod.id)
        guard
            independent || view["engineContainerIDs"][owner] == enrollment["ownerID"]
                || (stale && ["stop", "remove"].contains(action))
        else {
            throw conflict("the follower's namespace owner changed")
        }
        if view["generation"] != enrollment["generation"] {
            // A whole-project cold start incorporates the member into its boot plan.
            guard identity == .string(pod.id) && !view[enrolledKey].strings.contains(pod.service) else {
                throw conflict("the service's VM generation changed")
            }
            return view
        }
        if identity != .null {
            guard identity == .string(pod.id), view[enrolledKey].strings.contains(pod.service) else {
                throw conflict("the live service identity changed")
            }
            return view
        }
        guard action == "start" || action == "restart" else { return view }
        let enrolled = Set(view["engineContainerIDs"].stringMap.values).union([pod.id])
        let plan = try enginePodPlan(project: pod.project, including: enrolled, liveView: view)
        let updated = try await enginePodHost(
            independent ? "add-owner" : "add-follower", project: pod.project,
            args: enrollmentSelector(pod, enrollment: enrollment),
            input: plan, timeout: .seconds(600))
        guard updated["state"] == "running", updated["generation"] == enrollment["generation"],
            updated["engineContainerIDs"][pod.service] == .string(pod.id),
            independent || updated["engineContainerIDs"][owner] == enrollment["ownerID"],
            updated[enrolledKey].strings.contains(pod.service)
        else { throw conflict("the host did not confirm the new service identity") }
        return updated
    }

    private func enrollmentSelector(_ pod: PodGatewayMember, enrollment: JSON) -> [String] {
        var selector = [
            "--service", pod.service, "--engine-id", pod.id, "--generation", enrollment["generation"].string,
        ]
        if enrollment["kind"] != "owner" { selector += ["--owner-engine-id", enrollment["ownerID"].string] }
        return selector
    }

    private func detachEnginePodMember(_ pod: PodGatewayMember, receipt: JSON) async throws -> JSON {
        let enrollment = receipt["enrollment"]
        let owner = receipt["member"]["namespaceOwner"].string
        let independent = enrollment["kind"] == "owner"
        let view = try await enginePodHost(
            independent ? "remove-owner" : "remove-follower", project: pod.project,
            args: enrollmentSelector(pod, enrollment: enrollment))
        guard view["state"] == "running", view["generation"] == enrollment["generation"],
            independent || view["engineContainerIDs"][owner] == enrollment["ownerID"],
            view["engineContainerIDs"][pod.service] == .null
        else { throw conflict("the host did not confirm removal from the running project") }
        return view
    }

    private func renameEnginePodCandidate(_ request: Request, pod: PodGatewayMember, previous: String, view: JSON)
        async throws -> Response
    {
        guard request.body.isEmpty, request.query.keys.allSatisfy({ $0 == "name" }), request.query["name"]?.count == 1
        else { throw invalid("rename needs exactly one name and no body") }
        let requested = request.value("name")
        let name = requested.hasPrefix("/") ? String(requested.dropFirst()) : requested
        let snapshot = store.snapshot()
        guard !previous.isEmpty, name == pod.project + "-" + pod.service + "-1",
            snapshot.enginePodContainers[previous]?["removed"] == true,
            view["state"] == "stopped" || view["engineContainerIDs"][pod.service] == .string(previous)
        else { throw conflict("only the staged replacement can claim a retired service's name") }
        if pod.record.name == name { return Response() }
        guard !snapshot.containers.values.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }),
            try await podMember(name) == nil
        else { throw conflict("container name is already in use: " + name) }
        try store.update { $0.enginePodContainers[pod.id]?["name"] = .string(name) }
        var attributes = pod.record.eventAttributes
        attributes["name"] = .string(name)
        attributes["oldName"] = .string("/" + pod.record.name)
        emit("container", "rename", pod.id, labels: attributes)
        return Response()
    }

    private func removeEnginePodMember(
        _ pod: PodGatewayMember, receipt: JSON, view: JSON, retire registered: Bool, volumes: Bool
    ) async throws {
        let project = pod.project
        let group = store.snapshot().enginePodContainers.filter { $0.value["project"] == .string(project) }
        let remaining = group.filter { $0.key != pod.id && !$0.value["removed"].bool }
        // The registered VM still owns disks for removed members. Retire those receipts until group teardown.
        let retire = registered && !remaining.isEmpty
        if view["state"] == "running" && remaining.isEmpty {
            // The last Docker receipt can be a created service that never booted.
            // A retired member still ties the running project to its exact VM.
            let ids = view["engineContainerIDs"].stringMap
            let current: JSON? = ids[pod.service] == pod.id ? receipt : Optional.none
            guard
                let target = current
                    ?? group.values.first(where: { $0["removed"].bool && ids[$0["service"].string] == $0["id"].string })
            else { throw conflict("the last container cannot identify its running project") }
            try await enginePodHost(
                "down", project: project,
                args: ["--service", target["service"].string, "--engine-id", target["id"].string])
        }
        var disposable = [String]()
        if !retire && volumes { disposable += receipt["anonymous"].stringMap.values }
        if remaining.isEmpty {
            for row in group.values where row["removed"].bool && row["deleteAnonymous"].bool {
                disposable += row["anonymous"].stringMap.values
            }
        }
        try store.update { state in
            let retainPin =
                retire
                && group.values.contains(where: {
                    !$0["removed"].bool && $0["ownerFollowers"][pod.service] == .string(pod.id)
                })
            if receipt["pinned"].bool && !retainPin { state.enginePodImageTasks[pod.id] = enginePodImageTask(receipt) }
            if retire {
                state.enginePodContainers[pod.id]?["removed"] = true
                state.enginePodContainers[pod.id]?["pinned"] = .bool(retainPin && receipt["pinned"].bool)
                state.enginePodContainers[pod.id]?["deleteAnonymous"] = .bool(volumes)
            } else {
                state.enginePodContainers.removeValue(forKey: pod.id)
                if remaining.isEmpty {
                    for (key, item) in group {
                        if item["pinned"].bool { state.enginePodImageTasks[key] = enginePodImageTask(item) }
                        state.enginePodContainers.removeValue(forKey: key)
                    }
                }
                let inUse = state.enginePodVolumeNamesInUse
                for name in disposable where !inUse.contains(name) {
                    state.enginePodVolumes[name]?["DockAirDeleting"] = true
                }
            }
        }
        try await resumeEnginePodCleanup(project)
        emit("container", "destroy", pod.id, labels: pod.record.eventAttributes)
    }

    private func enginePodImageTask(_ receipt: JSON) -> JSON {
        [
            "id": receipt["id"], "project": receipt["project"], "service": receipt["service"],
            "image": receipt["member"]["image"], "imageID": receipt["imageID"],
        ]
    }

    private func enginePodImageArgs(_ task: JSON) -> [String] {
        [
            "--service", task["service"].string, "--engine-id", task["id"].string, "--image", task["image"].string,
            "--image-id", task["imageID"].string,
        ]
    }

    private func resumeEnginePodCleanup(_ project: String) async throws {
        for (id, task) in store.snapshot().enginePodImageTasks where task["project"] == .string(project) {
            try await enginePodHost("release-engine-image", project: project, args: enginePodImageArgs(task))
            try store.update { $0.enginePodImageTasks.removeValue(forKey: id) }
        }
        for volume in store.snapshot().enginePodVolumes.values
        where volume["DockAirDeleting"].bool && volume["Labels"]["com.docker.compose.project"] == .string(project) {
            try await removeEnginePodVolume(volume, deferAttached: true)
        }
    }
}

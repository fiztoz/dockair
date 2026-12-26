import Foundation
import SystemPackage

extension ContainerRecord {
    /// Identity of the source container, independent of tags in the current image catalog.
    var eventAttributes: JSON {
        var attributes = config["Labels"]
        attributes["name"] = .string(name)
        attributes["image"] = config["Image"]
        return attributes
    }
}

extension Gateway {
    func listContainers(_ request: Request) async throws -> Response {
        // A native create takes seconds, where Docker's is near-instant. `compose down` right
        // after a failed `up` would otherwise miss a container still being created and leave
        // it, and its network, behind. Wait for pending creates, bounded.
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while pendingCreates > 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let includeSize = try containerSizeRequested(request)
        let limit = try containerListLimit(request)
        if let values = request.query["filters"], values.count != 1 { throw invalid("filters accepts one query value") }
        let filters = try request.filters([
            "id", "name", "label", "status", "ancestor", "health", "before", "since", "exited", "volume", "network",
            "publish", "expose", "isolation", "is-task",
        ])
        let stateFilter = try ContainerStateFilter(filters)
        let portFilter = try ContainerPortFilter(filters)
        let taskFilter = try containerTaskFilter(filters)
        let patterns: [NSRegularExpression]
        do { patterns = try (filters["name"] ?? []).map { try NSRegularExpression(pattern: $0) } } catch {
            throw invalid("invalid name filter")
        }
        let pods = try await podMembers()
        var snapshot = store.snapshot()
        let onlyPods = !pods.isEmpty && snapshot.containers.isEmpty
        try snapshot.includePodMembers(pods)
        var records = try containerListWindow(request, filters: filters, snapshot: snapshot)
        let native = onlyPods ? [] : try await runtime.containers()
        let byName = Dictionary(native.map { ($0["id"].string, $0) }, uniquingKeysWith: { _, new in new })
        // Use the new logical membership if the native inventory already saw a completed replacement.
        let latest = store.snapshot()
        if records.contains(where: { record in
            guard byName[record.runtimeName] == nil, let current = latest.containers[record.id] else { return false }
            return current.runtimeName != record.runtimeName && byName[current.runtimeName] != nil
        }) {
            snapshot = latest
            try snapshot.includePodMembers(pods)
            records = try containerListWindow(request, filters: filters, snapshot: snapshot)
        }
        var result: [JSON] = records.compactMap { record in
            let pod = pods[record.id]
            let native = byName[record.runtimeName]
            let state = pod?.state ?? dockerContainerState(record, native)
            let stateMatches =
                pod == nil
                ? stateFilter.matches(record, native: native, state: state)
                : stateFilter.matches(state: state, confirmedExit: record.exitCode)
            guard
                request.flag("all") || limit != nil || stateFilter.includesStopped
                    || ["running", "restarting"].contains(state),
                stateMatches,
                matchesContainerMounts(record.mounts, filters["volume"]),
                pod?.matchesNetwork(filters["network"], networks: snapshot.networks)
                    ?? matchesContainerNetworks(record, networks: snapshot.networks, filters["network"]),
                pod?.matchesPorts(portFilter) ?? portFilter.matches(record),
                taskFilter != true,
                matches(
                    filters["health"],
                    {
                        (pod != nil
                            ? pod?.health?["Status"].string ?? "none" : healthStates[record.id]?.status ?? "none") == $0
                    }),
                matchesLabels(record.config["Labels"], filters["label"]),
                matches(filters["id"], { record.id.hasPrefix($0) }),
                matches(
                    filters["ancestor"],
                    {
                        $0 == record.config["Image"].string
                            || $0 == (pod?.imageID ?? native?["configuration"]["image"]["descriptor"]["digest"].string)
                    })
            else { return nil }
            // Moby matches the name with and without its slash (daemon/list.go), so an
            // anchored `^name$` filter, as testcontainers-go sends for reuse, matches.
            guard
                patterns.isEmpty
                    || patterns.contains(where: { pattern in
                        ["/" + record.name, record.name].contains {
                            pattern.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil
                        }
                    })
            else { return nil }
            return pod?.summary
                ?? containerSummary(record, native, networks: snapshot.networks, health: healthStates[record.id]?.json)
        }
        if let limit { result = Array(result.prefix(limit)) }
        if includeSize {
            for index in result.indices {
                guard let record = snapshot.containers[result[index]["Id"].string] else { continue }
                result[index] = try await containerSizeFields(
                    result[index], record: record, native: byName[record.runtimeName])
            }
        }
        return try Response(json: .array(result))
    }

    func createContainer(_ request: Request) async throws -> Response {
        try store.checkComposeVolumeInstances(request)
        var config = try request.json()
        // Dockerode and Docker.DotNet.Enhanced serialize query options into the JSON body,
        // using lower- and upper-case initial letters respectively. Validate every echo
        // against the query (including mixed aliases), then keep these out of Config.
        for (key, query) in [("name", "name"), ("platform", "platform"), ("Name", "name"), ("Platform", "platform")]
        where config[key] != .null {
            guard case .string(let value) = config[key], value == request.value(query) else {
                throw invalid("body \(key) must match the container-create query option")
            }
            config = .object(config.object.filter { $0.key != key })
        }
        if let response = try await createEnginePodMember(request, config: config) { return response }
        try validateCreate(config)
        let id = newID()
        let name = request.value("name").isEmpty ? "dockair-" + newID().prefix(12) : request.value("name")
        try checkName(String(name), limit: nil)
        guard name.count >= 2 else { throw invalid("Apple Container requires a name of at least two characters") }
        if name == "buildx_buildkit_default", imageRepository(config["Image"].string).hasSuffix("moby/buildkit") {
            throw await buildxFallbackRefusal()
        }
        let snapshot = store.snapshot()
        if snapshot.containers.values.contains(where: { $0.name.lowercased() == name.lowercased() }) {
            throw conflict("container name is already in use: \(name)")
        }
        if let pod = try await podMember(String(name)), pod.record.name.lowercased() == name.lowercased() {
            throw conflict("container name is already in use: \(name)")
        }
        let inheritedMounts = try composeInheritedMounts(request, config: config, snapshot: snapshot)
        var platform = request.value("platform")
        _ = try nativePlatform(platform)
        let image = try await runtime.image(config["Image"].string)
        let variant = try runnableImageVariant(image, platform: platform)
        var warnings: [String] = []
        if try noNewPrivileges(config["HostConfig"]) { warnings.append(noNewPrivilegesWarning) }
        if platform.isEmpty && variantPlatform(variant) != "linux/arm64" {
            // Moby's create warning (daemon/create.go); the VM then runs that platform.
            platform = variantPlatform(variant)
            warnings.append(
                "The requested image's platform (\(platform)) does not match the detected host platform"
                    + " (linux/arm64/v8) and no specific platform was requested")
        }
        let imageConfig = variant["config"]["config"]
        // The pod gateway routes by the request's own Compose label, not one a built image carries.
        let requestedProject = config["Labels"]["com.docker.compose.project"].optionalString
        try mergeProcessDefaults(&config, image: imageConfig)
        mergeImageConfig(&config, image: imageConfig)
        try mergeHealthcheck(&config, image: imageConfig)
        let (requirementSize, sizeWarning) = devContainerVMSize(config, defaults: runtime.defaultVMSize)
        if let sizeWarning { warnings.append(sizeWarning) }
        var volumes = config["Volumes"].object
        for target in imageConfig["Volumes"].object.keys { volumes[target] = [:] }
        config["Volumes"] = .object(volumes)
        let requestedNetworks = Set(config["NetworkingConfig"]["EndpointsConfig"].object.keys)
            .union([config["HostConfig"]["NetworkMode"].string])
        try await rejectPodNetworkAttachments(requestedNetworks)
        let network = try resolveContainerNetwork(
            &config, networks: snapshot.networks, composeProject: requestedProject)
        let serviceLinks = try resolveContainerLinks(config, network: network, snapshot: snapshot)
        var attachments = Set(config["NetworkingConfig"]["EndpointsConfig"].object.keys)
        if attachments.isEmpty { attachments.insert(network == "default" ? "bridge" : network) }
        let internalNames = try await verifyMultipleNetworkOwnership(
            attachments,
            resolveSingle: !attachments.isDisjoint(with: snapshot.networks.values.map { $0["Name"].string })
                || !config["ExposedPorts"].isEmpty || !config["HostConfig"]["PortBindings"].isEmpty)
        let internalOnly = attachments.isSubset(of: internalNames)
        let bindings = try internalOnly ? [] : requestedPortBindings(config)
        let hasDynamicPorts = bindings.contains { $0.hostPort == 0 }
        if hasDynamicPorts && network == "none" { throw unsupported("automatic ports with network mode none") }
        let nativePorts = hasDynamicPorts ? try await runtime.containers() : []
        let reservations = try allocatePublishedPorts(
            &config, bindings: bindings, excluding: reservedHostPorts(snapshot: snapshot, native: nativePorts))
        defer { reservations.release() }
        var mounts: [ResolvedMount]
        let created: [String]
        (mounts, created) = try store.resolveMounts(
            config, imageVolumes: imageDataPaths(imageConfig),
            imageWorkingDirectory: imageConfig["WorkingDir"].string, engineSocket: engineSocket,
            inheritedAnonymous: inheritedMounts)
        for index in mounts.indices where mounts[index].type == "volume" {
            if inheritedMounts[mounts[index].destination] == mounts[index].name { mounts[index].anonymous = true }
        }
        // A renamed Docker container retains its native identity. Compose can
        // then reuse the old Docker name while both VMs still exist. Apple's
        // container IDs are at most 63 characters (`ManagedContainer.nameValid`).
        let runtimeName =
            name.count > 63 || snapshot.containers.values.contains { $0.runtimeName.lowercased() == name.lowercased() }
            ? "dockair-" + id.prefix(48) : String(name)
        var record = ContainerRecord(
            id: id, name: String(name), runtimeName: runtimeName,
            created: Date().ISO8601Format(.init(includingFractionalSeconds: true)),
            config: config, platform: platform, mounts: mounts)
        record.serviceLinks = serviceLinks.isEmpty ? nil : serviceLinks
        record.requirementSize = requirementSize
        record.internalAttachments = internalNames.isEmpty ? nil : internalNames
        var nativeCreated = false
        do {
            if let owned = primaryServiceDNSNetwork(record, networks: snapshot.networks) {
                try validateServiceDNSMounts(record)
                record.serviceDNSPath = try await prepareServiceDNS(record, network: owned)
            }
            if !config["HostConfig"]["ExtraHosts"].strings.isEmpty {
                let covered =
                    mounts.map(\.destination) + tmpfsTargets(config).map { FilePath($0).lexicallyNormalized().string }
                if covered.contains(where: { ["/etc", "/etc/hosts"].contains($0) }) {
                    throw unsupported("mounts over /etc or /etc/hosts together with extra hosts")
                }
                let path = try hostsFilePath(record)
                record.hostsPath = path
                if let path { try await writeHostsFile(path, record: record) }
            }
            try await runtime.create(record, network: network)
            nativeCreated = true
            // The image tag may move between the initial config lookup and Apple's own creation.
            // Only the resulting native container identifies the index and platform actually used.
            if request.flag("dockairManifest"), let native = try? await runtime.container(record.runtimeName),
                native["configuration"]["labels"]["io.dockair.id"].string == record.id
            {
                let root = native["configuration"]["image"]["descriptor"]
                if let child = try? await runnableImageManifest(
                    root: root, platform: native["configuration"]["platform"], runtime: runtime)
                {
                    record.imageManifest = ContainerImageManifest(root: root["digest"].string, descriptor: child)
                }
            }
            try Task.checkCancellation()
            try await copyImageContent(record)
            try store.update {
                $0.containers[id] = record
                $0.pristineVolumes.subtract(record.mounts.map(\.name))
            }
        } catch {
            if nativeCreated {
                do { try await runtime.delete(record.runtimeName, force: true) } catch {
                    throw APIError(
                        500,
                        "State save failed and native container \(record.runtimeName) needs manual cleanup: \(error)")
                }
            }
            for name in created { try? store.removeVolume(name) }
            if let path = record.serviceDNSPath { try? FileManager.default.removeItem(atPath: path) }
            if let path = record.hostsPath { try? FileManager.default.removeItem(atPath: path) }
            throw error
        }
        if let warning = logConfigWarning(config["HostConfig"]["LogConfig"]) { warnings.append(warning) }
        var eventLabels = config["Labels"]
        eventLabels["name"] = .string(record.name)
        eventLabels["image"] = config["Image"]
        emit("container", "create", id, labels: eventLabels)
        return try Response(201, json: ["Id": .string(id), "Warnings": .strings(warnings)])
    }

    func lifecycle(_ request: Request, ref: String, action: String) async throws -> Response {
        let (record, native) = try await lookup(ref)
        if let native, native["configuration"]["labels"]["io.dockair.id"].string != record.id {
            throw conflict("container ownership changed before \(action)")
        }
        let running = containerState(native) == "running"
        if action == "start" && running { return Response(304) }
        let timeout = try stopTimeout(request, config: record.config)
        if action == "kill" && !running && !record.restartPending {
            throw conflict("container is not running: \(record.name)")
        }
        if ["stop", "kill", "restart"].contains(action) { try setManualStop(record) }
        if action == "stop" && !running { return Response(record.restartPending ? 204 : 304) }
        if action == "stop" || action == "restart" && running {
            try await runtime.stop(
                record.runtimeName, seconds: timeout,
                signal: request.value("signal").isEmpty ? nil : request.value("signal"))
        }
        if action == "start" || action == "restart" {
            try await startContainer(record)
        }
        if action == "kill", running {
            try await runtime.kill(
                record.runtimeName, signal: request.value("signal").isEmpty ? "KILL" : request.value("signal"))
        }
        emit("container", action, record.id, labels: record.eventAttributes)
        return Response()
    }

    func renameContainer(_ request: Request, ref: String) async throws -> Response {
        guard request.body.isEmpty, request.query.keys.allSatisfy({ $0 == "name" }),
            request.query["name"]?.count == 1
        else { throw invalid("rename needs exactly one name and no body") }
        let requested = request.value("name")
        let name = requested.hasPrefix("/") ? String(requested.dropFirst()) : requested
        try checkName(name, limit: nil)
        let (record, native) = try await lookup(ref)
        if let native, native["configuration"]["labels"]["io.dockair.id"].string != record.id {
            throw conflict("container ownership changed before rename")
        }
        if record.serviceDNSPath != nil && discoveryName(name) == "dockair-dns-ready.invalid" {
            throw invalid("reserved container DNS name")
        }
        if let pod = try await podMember(name), pod.record.name.lowercased() == name.lowercased() {
            throw conflict("container name is already in use: \(name)")
        }
        try store.update { snapshot in
            guard !snapshot.containers.values.contains(where: { $0.name.lowercased() == name.lowercased() }) else {
                throw conflict("container name is already in use: \(name)")
            }
            snapshot.containers[record.id]?.name = name
        }
        var labels = record.config["Labels"]
        labels["image"] = record.config["Image"]
        labels["name"] = .string(name)
        labels["oldName"] = .string("/" + record.name)
        emit("container", "rename", record.id, labels: labels)
        return Response()
    }

    func recordExit(_ id: String, runID: String, started: String?, code: Int32) {
        guard monitorRunIDs[id] == runID else { return }
        observedExits.finish(runID, code: code)
        do {
            try store.update {
                guard $0.containers[id] != nil else { return }
                $0.containers[id]?.runID = runID
                $0.containers[id]?.observedStart = started
                $0.containers[id]?.exitCode = code
                $0.containers[id]?.finishedAt = nowString()
                $0.containers[id]?.terminalID = nil
                if let record = $0.containers[id] {
                    $0.containers[id]?.restartPending = restartAfterExit(record, code: code)
                }
            }
        } catch { FileHandle.standardError.write(Data("DockAir: cannot persist exit status: \(error)\n".utf8)) }
        healthTasks.removeValue(forKey: id)?.cancel()
        let record = store.snapshot().containers[id]
        if let record, record.restartPending { scheduleRestart(record) }
        var labels = record?.config["Labels"] ?? [:]
        labels["exitCode"] = .string(String(code))
        if let record {
            labels["name"] = .string(record.name)
            labels["image"] = record.config["Image"]
        }
        emit("container", "die", id, labels: labels)
        monitors.removeValue(forKey: id)
        monitorRunIDs.removeValue(forKey: id)
        monitorStarts.removeValue(forKey: id)
    }

    func waitContainer(_ request: Request, ref: String) async throws -> Response {
        let nextExit = request.value("condition") == "next-exit"
        if !["", "not-running", "next-exit", "removed"].contains(request.value("condition")) {
            throw unsupported("wait condition " + request.value("condition"))
        }
        let (record, native) = try await lookup(ref)
        if request.value("condition") == "removed" {
            let waiter = observedExits.wait(container: record.id)
            return Response(contentType: "application/json") { output in
                while true {
                    try Task.checkCancellation()
                    let removal = waiter.removal
                    if removal.finished {
                        guard let code = removal.code else {
                            throw unsupported("removed container's exit status was not observed")
                        }
                        try await output.json(["StatusCode": .integer(Int64(code))])
                        return
                    }
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
        }
        let state = dockerContainerState(record, native)
        let running = ["running", "restarting"].contains(state)
        if state == "running", let started = native?["status"]["startedDate"].optionalString,
            monitorStarts[record.id] != started && record.observedStart != started
        {
            throw APIError(503, "native run changed; waiting for reconciliation")
        }
        if !nextExit && state == "created" { return try Response(json: ["StatusCode": 0]) }
        if !nextExit, state == "exited", let code = record.exitCode,
            record.observedStart == native?["status"]["startedDate"].optionalString
        {
            return try Response(json: ["StatusCode": .integer(Int64(code))])
        }
        if !nextExit, state == "dead" {
            if let code = record.exitCode { return try Response(json: ["StatusCode": .integer(Int64(code))]) }
            throw unsupported("waiting for a run whose exit status was not observed; start it through this daemon")
        }
        guard nextExit && !running || monitors[record.id] != nil || observedExits.runID(container: record.id) != nil
        else {
            throw unsupported("waiting for a run whose exit status was not observed; start it through this daemon")
        }
        let store = store
        let observations = observedExits
        let waiter = observations.wait(container: record.id, nextRun: nextExit && state != "running")
        return Response(contentType: "application/json") { output in
            while true {
                try Task.checkCancellation()
                // AutoRemove can retire metadata before this response starts
                // streaming. Its registration keeps the completed exit alive.
                if record.config["HostConfig"]["AutoRemove"].bool, let target = waiter.runID {
                    if let code = observations.code(target) {
                        try await output.json(["StatusCode": .integer(Int64(code))])
                        return
                    }
                    if let failure = observations.failure(target) { throw APIError(503, failure) }
                }
                let current = try store.container(record.id)
                if !nextExit {
                    if current.restartPending {
                        try await Task.sleep(for: .milliseconds(50))
                        continue
                    }
                    waiter.followCurrent()
                }
                if let target = waiter.runID {
                    if let failure = observations.failure(target) { throw APIError(503, failure) }
                    if let code = observations.code(target) {
                        try await output.json(["StatusCode": .integer(Int64(code))])
                        return
                    }
                    if current.runID == target, let code = current.exitCode {
                        try await output.json(["StatusCode": .integer(Int64(code))])
                        return
                    }
                }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    func deleteContainer(_ request: Request, ref: String, automatic: Bool = false) async throws -> Response {
        if request.flag("link") { throw unsupported("container links") }
        let record = try await stockContainer(ref)
        if record.networkReplacementCleanup != nil { try await finishNetworkReplacement(record.id) }
        let native: JSON?
        do { native = try await runtime.container(record.runtimeName) } catch {
            guard runtimeError(error).status == 404 else { throw error }
            native = nil
        }
        if native != nil { observedExits.setPendingRemovalCode(container: record.id, code: nil) }
        if let native, native["configuration"]["labels"]["io.dockair.id"].string != record.id {
            throw conflict("container ownership changed before removal")
        }
        if automatic {
            guard record.config["HostConfig"]["AutoRemove"].bool, monitors[record.id] == nil,
                native == nil
                    || (native?["status"]["state"].string == "stopped"
                        && native?["status"]["startedDate"].optionalString != nil)
            else { throw conflict("container is not ready for automatic removal") }
        } else if !request.flag("force") {
            if record.restartPending { throw conflict("container is restarting; use force to remove it") }
            if record.exitCode != nil, record.observedStart != nil { try await awaitNativeTeardown(record) }
        }
        let removalCode: Int32?
        if let native, native["status"]["startedDate"].optionalString == nil, !undatedNativeStop(record, native) {
            removalCode = 0
        } else if native == nil || record.observedStart == native?["status"]["startedDate"].optionalString {
            removalCode =
                record.exitCode ?? observedExits.code(observedExits.runID(container: record.id) ?? "")
                ?? (native == nil ? observedExits.pendingRemovalCode(container: record.id) : nil)
        } else {
            removalCode = nil
        }
        do { try await runtime.delete(record.runtimeName, force: request.flag("force")) } catch {
            if runtimeError(error).status != 404 { throw error }
        }
        // Native deletion and metadata commit are separate effects. Retain a
        // known result for a same-gateway retry, but do not finish waiters yet.
        observedExits.setPendingRemovalCode(container: record.id, code: removalCode)
        await removeExecs(container: record.id)
        if automatic || request.flag("v") {
            // Retain the container record until anonymous-volume cleanup and
            // metadata persistence succeed, so reconciliation can retry errors.
            let keep = Set(request.query["dockair-keep-volume"] ?? [])
            for mount in record.mounts where mount.anonymous && !keep.contains(mount.name) {
                let snapshot = store.snapshot()
                guard snapshot.volumes[mount.name] != nil,
                    !snapshot.containers.values.contains(where: {
                        $0.id != record.id && $0.mounts.contains { $0.name == mount.name }
                    })
                else { continue }
                try store.removeVolume(mount.name, ignoringContainer: record.id)
            }
        }
        try store.update { $0.containers.removeValue(forKey: record.id) }
        WorkloadLog.remove(directory: store.directory, id: record.id)
        if let path = record.serviceDNSPath,
            let network = primaryServiceDNSNetwork(record, networks: store.snapshot().networks),
            path == (try? serviceDNSDirectory(network["ID"].string)).map({ $0 + "/" + record.id + ".resolv" })
        {
            try? FileManager.default.removeItem(atPath: path)
        }
        if let path = record.hostsPath, path == store.directory + "/hosts/" + record.id {
            try? FileManager.default.removeItem(atPath: path)
        }
        if let console = consoles.removeValue(forKey: record.id) { await console.finish() }
        monitors.removeValue(forKey: record.id)?.cancel()
        healthTasks.removeValue(forKey: record.id)?.cancel()
        healthStates.removeValue(forKey: record.id)
        restartDeadlines.removeValue(forKey: record.id)
        restartBackoff.removeValue(forKey: record.id)
        evaluatedUndatedRuns.removeValue(forKey: record.id)
        monitorRunIDs.removeValue(forKey: record.id)
        monitorStarts.removeValue(forKey: record.id)
        observedExits.retire(container: record.id, exitCode: removalCode)
        ConsoleInput.remove(directory: store.directory, id: record.terminalID)
        var eventLabels = record.config["Labels"]
        eventLabels["image"] = record.config["Image"]
        eventLabels["name"] = .string(record.name)
        emit("container", "destroy", record.id, labels: eventLabels)
        return Response()
    }

    /// Removal holds the mutation gate while Apple tears the VM down. Fifteen
    /// seconds covers teardown under heavy concurrent load on Apple Container
    /// 1.6.0, where five seconds made `docker rm` after an exit return 503.
    private func awaitNativeTeardown(_ record: ContainerRecord) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while true {
            let native: JSON
            do { native = try await runtime.container(record.runtimeName) } catch {
                if runtimeError(error).status == 404 { return }
                throw error
            }
            guard native["configuration"]["labels"]["io.dockair.id"].string == record.id,
                undatedNativeStop(record, native)
                    || native["status"]["startedDate"].optionalString == record.observedStart
            else {
                throw conflict("native container changed while waiting for teardown")
            }
            if containerState(native) != "running" { return }
            guard !closing, ContinuousClock.now < deadline else {
                throw APIError(503, "native VM teardown is still in progress; retry removal")
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}

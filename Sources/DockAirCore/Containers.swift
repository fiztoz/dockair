import Foundation

extension Gateway {
    func listContainers(_ request: Request) async throws -> Response {
        let filters = try request.filters(["id", "name", "label", "status", "ancestor"])
        let patterns: [NSRegularExpression]
        do { patterns = try (filters["name"] ?? []).map { try NSRegularExpression(pattern: $0) } } catch {
            throw invalid("invalid name filter")
        }
        let native = try await runtime.containers()
        let byName = Dictionary(native.map { ($0["id"].string, $0) }, uniquingKeysWith: { _, new in new })
        let snapshot = store.snapshot()
        let result: [JSON] = snapshot.containers.values.sorted { $0.id < $1.id }.compactMap { record in
            let native = byName[record.runtimeName]
            let state = containerState(native)
            guard request.flag("all") || state == "running",
                matchesLabels(record.config["Labels"], filters["label"]),
                matches(filters["id"], { record.id.hasPrefix($0) }), matches(filters["status"], { state == $0 }),
                matches(
                    filters["ancestor"],
                    {
                        $0 == record.config["Image"].string
                            || $0 == native?["configuration"]["image"]["descriptor"]["digest"].string
                    })
            else { return nil }
            let name = "/" + record.name
            guard
                patterns.isEmpty
                    || patterns.contains(where: {
                        $0.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
                    })
            else { return nil }
            return containerSummary(record, native, networks: snapshot.networks)
        }
        return try Response(json: .array(result))
    }

    func createContainer(_ request: Request) async throws -> Response {
        var config = try request.json()
        try validateCreate(config)
        let id = newID()
        let name = request.value("name").isEmpty ? "dockair-" + newID().prefix(12) : request.value("name")
        try checkName(String(name))
        guard name.count >= 2 else { throw invalid("Apple Container requires a name of at least two characters") }
        let snapshot = store.snapshot()
        if snapshot.containers.values.contains(where: { $0.name.lowercased() == name.lowercased() }) {
            throw conflict("container name is already in use: \(name)")
        }
        let platform = request.value("platform")
        _ = try nativePlatform(platform)
        let image = try await runtime.image(config["Image"].string)
        guard let variant = imageVariant(image, platform: platform) else { throw missing("image platform", platform) }
        let imageConfig = variant["config"]["config"]
        try mergeProcessDefaults(&config, image: imageConfig)
        mergeImageConfig(&config, image: imageConfig)
        var volumes = config["Volumes"].object
        for target in imageConfig["Volumes"].object.keys { volumes[target] = [:] }
        config["Volumes"] = .object(volumes)
        var network = config["HostConfig"]["NetworkMode"].string
        for name in config["NetworkingConfig"]["EndpointsConfig"].object.keys {
            guard network.isEmpty || network == name else {
                throw unsupported("mismatched NetworkMode and EndpointsConfig")
            }
            network = name
        }
        if let record = snapshot.networks[network] { network = record["Name"].string }
        network = try nativeNetwork(network)
        var host = config["HostConfig"]
        host["NetworkMode"] = .string(network == "default" ? "bridge" : network)
        config["HostConfig"] = host
        let (mounts, created) = try store.resolveMounts(config)
        let record = ContainerRecord(
            id: id, name: String(name), runtimeName: String(name), created: nowString(),
            config: config, platform: platform, mounts: mounts)
        var nativeCreated = false
        do {
            try await runtime.create(record, network: network)
            nativeCreated = true
            try store.update { $0.containers[id] = record }
        } catch {
            if nativeCreated {
                do { try await runtime.delete(record.runtimeName, force: true) } catch {
                    throw APIError(
                        500,
                        "State save failed and native container \(record.runtimeName) needs manual cleanup: \(error)")
                }
            }
            for name in created { try? store.removeVolume(name) }
            throw error
        }
        var warnings: [String] = []
        if mounts.contains(where: { $0.type == "volume" }) {
            warnings.append("DockAir volumes use host directory shares; image content is not copied into new volumes.")
        }
        if imageConfig["Healthcheck"] != .null { warnings.append("Image HEALTHCHECK is not executed by DockAir.") }
        var eventLabels = config["Labels"]
        eventLabels["name"] = .string(record.name)
        eventLabels["image"] = config["Image"]
        emit("container", "create", id, labels: eventLabels)
        return try Response(201, json: ["Id": .string(id), "Warnings": .strings(warnings)])
    }

    func lifecycle(_ request: Request, ref: String, action: String) async throws -> Response {
        let (record, native) = try await lookup(ref)
        let running = containerState(native) == "running"
        if action == "start" && running || action == "stop" && !running { return Response(304) }
        let timeout = request.value("t").isEmpty ? 10 : Int32(request.value("t"))
        guard let timeout, (0...3600).contains(timeout) else { throw invalid("stop timeout must be 0–3600 seconds") }
        if action == "stop" || action == "restart" && running {
            try await runtime.stop(
                record.runtimeName, seconds: timeout,
                signal: request.value("signal").isEmpty ? nil : request.value("signal"))
        }
        if action == "start" || action == "restart" {
            let runID = newID()
            let process = try await runtime.start(record.runtimeName)
            let started = try await runtime.container(record.runtimeName)["status"]["startedDate"].optionalString
            var persistError: (any Error)?
            do {
                try store.update {
                    $0.containers[record.id]?.runID = runID
                    $0.containers[record.id]?.observedStart = started
                    $0.containers[record.id]?.exitCode = nil
                    $0.containers[record.id]?.finishedAt = nil
                }
            } catch { persistError = error }
            observedExits.started(container: record.id, runID: runID)
            monitors[record.id]?.cancel()
            monitorRunIDs[record.id] = runID
            monitors[record.id] = Task {
                do {
                    let code = try await process.wait()
                    self.recordExit(record.id, runID: runID, started: started, code: code)
                } catch {
                    // A daemon/runtime restart can lose observation. Never invent an exit code.
                }
            }
            if let persistError {
                throw APIError(500, "container started but state could not be saved: \(persistError)")
            }
        }
        if action == "kill" {
            guard running else { throw conflict("container is not running: \(record.name)") }
            try await runtime.kill(
                record.runtimeName, signal: request.value("signal").isEmpty ? "KILL" : request.value("signal"))
        }
        var eventLabels = record.config["Labels"]
        eventLabels["name"] = .string(record.name)
        eventLabels["image"] = record.config["Image"]
        emit("container", action, record.id, labels: eventLabels)
        return Response()
    }

    private func recordExit(_ id: String, runID: String, started: String?, code: Int32) {
        guard monitorRunIDs[id] == runID else { return }
        observedExits.finish(runID, code: code)
        do {
            try store.update {
                guard $0.containers[id] != nil else { return }
                $0.containers[id]?.runID = runID
                if $0.containers[id]?.observedStart == nil { $0.containers[id]?.observedStart = started }
                $0.containers[id]?.exitCode = code
                $0.containers[id]?.finishedAt = nowString()
            }
            var labels = store.snapshot().containers[id]?.config["Labels"] ?? [:]
            labels["exitCode"] = .string(String(code))
            if let name = store.snapshot().containers[id]?.name { labels["name"] = .string(name) }
            emit("container", "die", id, labels: labels)
        } catch { FileHandle.standardError.write(Data("DockAir: cannot persist exit status: \(error)\n".utf8)) }
        monitors.removeValue(forKey: id)
        monitorRunIDs.removeValue(forKey: id)
    }

    func waitContainer(_ request: Request, ref: String) async throws -> Response {
        let nextExit = request.value("condition") == "next-exit"
        if !["", "not-running", "next-exit"].contains(request.value("condition")) {
            throw unsupported("wait condition " + request.value("condition"))
        }
        let (record, native) = try await lookup(ref)
        let state = containerState(native)
        let running = state == "running"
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
        let initialRun = record.runID
        return Response(contentType: "application/json") { output in
            var target = nextExit && !running ? nil : initialRun
            while true {
                try Task.checkCancellation()
                let current = try store.container(record.id)
                let live = observations.runID(container: record.id)
                if target == nil, let live, live != initialRun { target = live }
                if target == nil, current.runID != initialRun { target = current.runID }
                if let target, let live, live != target { throw conflict("container restarted while waiting") }
                if let target {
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

    func deleteContainer(_ request: Request, ref: String) async throws -> Response {
        if request.flag("link") { throw unsupported("container links") }
        let record = try store.container(ref)
        do { try await runtime.delete(record.runtimeName, force: request.flag("force")) } catch {
            if runtimeError(error).status != 404 { throw error }
        }
        try store.update { $0.containers.removeValue(forKey: record.id) }
        monitors.removeValue(forKey: record.id)?.cancel()
        monitorRunIDs.removeValue(forKey: record.id)
        observedExits.remove(container: record.id)
        if request.flag("v") { for mount in record.mounts where mount.anonymous { try store.removeVolume(mount.name) } }
        var eventLabels = record.config["Labels"]
        eventLabels["name"] = .string(record.name)
        emit("container", "destroy", record.id, labels: eventLabels)
        return Response()
    }
}

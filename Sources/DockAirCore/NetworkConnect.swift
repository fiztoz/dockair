import Darwin
import Foundation

extension Gateway {
    /// Apple's stopped configuration fixes its NICs at creation. Keep the old resource usable
    /// until a second, fully populated native configuration can take over the Docker identity.
    func connectContainer(_ request: Request, networkRef: String) async throws -> Response {
        let body = try request.json()
        try checkFields(body, allowed: ["Container", "EndpointConfig"])
        try validateTypes(body, strings: ["Container"], maps: ["EndpointConfig"])
        guard !body["Container"].string.isEmpty else { throw invalid("network connect requires a container") }
        if try await podNetwork(networkRef) != nil { throw conflict("a stock container cannot join a project network") }
        let network = try storedNetwork(networkRef) ?? ["ID": "dockair-default", "Name": "bridge"]
        let id = try await stockContainer(body["Container"].string).id
        try await finishNetworkReplacement(id)
        let previous = try store.container(id)
        try await verifyNeverStarted(previous)
        let networks = store.snapshot().networks
        let plan = try connectedContainerConfig(
            previous, network: network, endpoint: body["EndpointConfig"], networks: networks)
        var next = previous
        next.config = plan.config
        next.runtimeName = "dockair-net-" + newID().prefix(40)
        let names = containerNetworkNames(next)
        let internalNames = try await verifyMultipleNetworkOwnership(names)
        next.internalAttachments = internalNames.isEmpty ? nil : internalNames
        // Apple fixes forwards at creation. Activate the original Docker request only when
        // the staged guest gains its first routed network.
        var portReservations: PortReservations?
        if previous.hasOnlyInternalNetworks && !next.hasOnlyInternalNetworks {
            let bindings = try requestedPortBindings(next.config)
            let live = bindings.contains { $0.hostPort == 0 } ? try await runtime.containers() : []
            portReservations = try allocatePublishedPorts(
                &next.config, bindings: bindings, excluding: reservedHostPorts(snapshot: store.snapshot(), native: live)
            )
        }
        defer { portReservations?.release() }
        guard let resolver = primaryServiceDNSNetwork(next, networks: networks) else {
            throw conflict("cannot determine the service DNS network")
        }
        let newResolver = resolver["ID"].string
        let oldResolver = previous.serviceDNSPath.flatMap { _ in
            primaryServiceDNSNetwork(previous, networks: networks)?["ID"].string
        }
        let intent = NetworkReplacementCleanup(
            runtimeName: next.runtimeName, resolverNetworkID: newResolver == oldResolver ? nil : newResolver)
        try store.update { $0.containers[id]?.networkReplacementCleanup = intent }
        do {
            next.serviceDNSPath = try await prepareServiceDNS(next, network: resolver)
            try await runtime.stageNetworkReplacement(from: previous, to: next, primary: plan.primary)
            try await verifyNeverStarted(previous)
            try await verifyNeverStarted(next)
            try await verifyMultipleNetworkOwnership(names)
            try Task.checkCancellation()
            next.networkReplacementCleanup = NetworkReplacementCleanup(
                runtimeName: previous.runtimeName, resolverNetworkID: oldResolver == newResolver ? nil : oldResolver)
            try store.update { $0.containers[id] = next }
        } catch {
            do { try await finishNetworkReplacement(id) } catch let cleanupError {
                throw APIError(503, "Network connect failed (\(error)); cleanup will retry: \(cleanupError)")
            }
            throw error
        }
        emitNetwork("connect", record: network, containerID: id)
        // Once the new identity is durable, a retry is a duplicate connect. Retire the old
        // configuration now when possible. Reconciliation and start also drain this journal.
        do { try await finishNetworkReplacement(id) } catch {
            FileHandle.standardError.write(Data("DockAir: network cleanup for \(id) will retry: \(error)\n".utf8))
        }
        return Response(200)
    }

    private func verifyNeverStarted(_ record: ContainerRecord) async throws {
        let native = try await runtime.container(record.runtimeName)
        guard native["id"].string == record.runtimeName,
            native["configuration"]["labels"]["io.dockair.id"].string == record.id
        else { throw conflict("container ownership changed before network connect") }
        guard native["status"]["state"].string == "stopped", native["status"]["startedDate"].optionalString == nil,
            record.runID == nil, record.observedStart == nil, record.exitCode == nil, record.finishedAt == nil,
            !record.restartPending, record.restartCount == 0
        else {
            throw unsupported("network connect after first start; recreate the container with the required networks")
        }
    }

    /// Called under the mutation gate. The record always identifies the survivor, including
    /// when the daemon died between native creation, the metadata commit, and native deletion.
    func finishNetworkReplacement(_ id: String) async throws {
        let record = try store.container(id)
        guard let cleanup = record.networkReplacementCleanup else { return }
        guard cleanup.runtimeName != record.runtimeName else {
            throw conflict("network cleanup refers to the active container")
        }
        do {
            let extra = try await runtime.container(cleanup.runtimeName)
            if extra["id"].string == cleanup.runtimeName, extra["configuration"]["labels"]["io.dockair.id"].string == id
            {
                guard extra["status"]["state"].string == "stopped", extra["status"]["startedDate"].optionalString == nil
                else { throw conflict("staged network container was started outside DockAir: \(cleanup.runtimeName)") }
                try await runtime.delete(cleanup.runtimeName, force: false)
            }
        } catch {
            if runtimeError(error).status != 404 { throw error }
        }
        if let resolverID = cleanup.resolverNetworkID {
            let path = try serviceDNSDirectory(resolverID) + "/" + id + ".resolv"
            guard path != record.serviceDNSPath else { throw conflict("network cleanup refers to the active resolver") }
            if unlink(path) != 0 && errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        try store.update { $0.containers[id]?.networkReplacementCleanup = nil }
    }
}

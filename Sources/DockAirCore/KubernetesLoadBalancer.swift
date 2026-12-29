import Foundation

/// A read-only local frontend. Kubernetes still balances each TCP connection via kube-proxy.
private struct BalancerTarget: Sendable {
    let cluster: String
    let record: Kubernetes.Record
    let address: String
    let service: String
    let namespace: String
    let uid: String
    let spec: JSON

    func verify(_ client: Kubernetes) async throws {
        let current = try client.record(cluster)
        let inventory = try await client.runtime.inventory()
        guard current.uuid == record.uuid, record.owned(inventory), current.owned(inventory),
            inventory.nodes[record.id]?.address == address
        else { throw conflict("LoadBalancer cluster or node address changed") }
        try verifyService(await client.service(service, namespace, record))
    }

    func verifyService(_ live: JSON) throws {
        let metadata = live["metadata"]
        guard metadata["uid"].string == uid, metadata["name"].string == service,
            metadata["namespace"].string == namespace, metadata["deletionTimestamp"] == .null, live["spec"] == spec
        else { throw conflict("LoadBalancer Service changed or is being deleted; inspect it before restarting") }
    }

    func ports(ephemeral: Bool) throws -> [(service: Int, node: Int)] {
        guard spec["type"] == "LoadBalancer", spec["loadBalancerClass"] == .null,
            spec["allocateLoadBalancerNodePorts"] != false, spec["loadBalancerSourceRanges"].array.isEmpty,
            ["", "Cluster"].contains(spec["externalTrafficPolicy"].string)
        else {
            throw unsupported(
                "local balancing requires an unclassified LoadBalancer with Cluster traffic policy, "
                    + "no source ranges and allocated NodePorts")
        }
        guard !spec["selector"].object.isEmpty else { throw unsupported("local balancing without a selector") }
        let ports = spec["ports"].array
        guard (1...16).contains(ports.count) else { throw unsupported("local balancing outside 1–16 TCP ports") }
        var services = Set<Int>()
        var nodes = Set<Int>()
        return try ports.map { entry in
            let port = Int(entry["port"].int)
            let node = Int(entry["nodePort"].int)
            guard entry["protocol"] == "TCP", (1...65535).contains(port), (1...65535).contains(node),
                services.insert(port).inserted, nodes.insert(node).inserted
            else { throw unsupported("local balancing requires distinct TCP ports with allocated NodePorts") }
            guard ephemeral || port >= 1024 else { throw invalid("use --ephemeral for Service ports below 1024") }
            return (port, node)
        }
    }
}

/// Don't start a kubectl process for every queued socket in a burst. Only simultaneous checks share a read.
private actor BalancerGuard {
    private var pending: Task<Void, any Error>?
    private var failure: (any Error)?
    private var active = false

    func activate() { active = true }

    func check(_ client: Kubernetes, _ target: BalancerTarget) async throws {
        guard active else { throw conflict("LoadBalancer is not ready") }
        if let failure { throw failure }
        if let pending { return try await pending.value }
        let task = Task { try await target.verify(client) }
        pending = task
        defer { pending = nil }
        do { try await task.value } catch {
            failure = error
            throw error
        }
    }
}

private struct BalancerPort: Sendable {
    let relay: LoopbackRelay
    let lease: ForwardLease
    let mapping: String

    static func close(_ ports: [Self]) async {
        await withTaskGroup(of: Void.self) { group in
            for port in ports {
                group.addTask {
                    await port.relay.stop()
                    port.lease.remove()
                }
            }
        }
    }
}

extension Kubernetes {
    public func loadBalancer(
        _ name: String, service: String, namespace: String, ephemeral: Bool, ready: @Sendable ([String]) -> Void
    ) async throws {
        try KubernetesForward.validateNames(service, namespace)
        try prepare()
        let gate = BalancerGuard()
        let (target, ports) = try await exclusive {
            try await openBalancer(name, service, namespace, ephemeral, gate)
        }
        var failure: (any Error)?
        do {
            if !Task.isCancelled {
                await gate.activate()
                ready(ports.map(\.mapping))
            }
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(1))
                if ports.contains(where: { $0.lease.closeRequested }) { break }
                try await gate.check(self, target)
            }
        } catch {
            if !Task.isCancelled && !ports.contains(where: { $0.lease.closeRequested }) { failure = error }
        }
        await Task { await BalancerPort.close(ports) }.value
        if let failure { throw failure }
    }

    private func openBalancer(
        _ name: String, _ service: String, _ namespace: String, _ ephemeral: Bool, _ gate: BalancerGuard
    ) async throws -> (BalancerTarget, [BalancerPort]) {
        let record = try record(name)
        let inventory = try await runtime.inventory()
        guard record.owned(inventory), let address = inventory.nodes[record.id]?.address else {
            throw conflict("cluster \(name) cannot forward ports: \(record.state(inventory))")
        }
        let live = try await self.service(service, namespace, record)
        let uid = live["metadata"]["uid"].string
        guard UUID(uuidString: uid) != nil else { throw conflict("missing LoadBalancer Service identity") }
        let target = BalancerTarget(
            cluster: name, record: record, address: address, service: service, namespace: namespace, uid: uid,
            spec: live["spec"])
        try target.verifyService(live)
        let mappings = try target.ports(ephemeral: ephemeral)
        var ports = [BalancerPort]()
        do {
            for (port, node) in mappings {
                let relay = try await LoopbackRelay.start(
                    port: ephemeral ? 0 : port, host: address, targetPort: node,
                    retryRefusedFor: .seconds(0), authorize: { try await gate.check(self, target) }, unreachable: {})
                let contents = ForwardLease.Contents(
                    namespace: namespace, service: service, port: port, hostPort: relay.port)
                let path = directory.appendingPathComponent(record.id + ".forward-" + newID().prefix(12)).path
                do {
                    let lease = try ForwardLease.create(path, contents)
                    ports.append(BalancerPort(relay: relay, lease: lease, mapping: contents.description))
                } catch {
                    await relay.stop()
                    throw error
                }
            }
            try await target.verify(self)
            return (target, ports)
        } catch {
            await BalancerPort.close(ports)
            throw error
        }
    }
}

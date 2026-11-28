import Foundation

extension Gateway {
    /// A blank project selects a Docker container name. A project selects the service label
    /// shared by replicas. Network aliases remain scoped to the guests on that network.
    public func hostDNSAddresses(service: String, project: String) async throws -> [String] {
        guard let serviceName = discoveryName(service), service == serviceName,
            project.isEmpty ? !service.contains(".") : (discoveryName(project) == project && !project.contains("."))
        else { throw invalid("invalid host DNS name") }
        async let containers = runtime.containers()
        async let networks = runtime.networks()
        let (live, bridges) = try await (containers, networks)
        return hostServiceAddresses(
            service: service, project: project, snapshot: store.snapshot(), containers: live, networks: bridges)
    }
}

func hostServiceAddresses(
    service: String, project: String, snapshot: Snapshot, containers: [JSON], networks: [JSON]
) -> [String] {
    let live = Dictionary(grouping: containers, by: { $0["id"].string })
    let owned = Dictionary(grouping: ownedDiscoveryNetworks(snapshot, networks).values, by: { $0["Name"].string })
    let hasDefault = networks.filter { $0["id"].string == "default" }.count == 1
    var addresses = Set<String>()
    for record in snapshot.containers.values {
        if project.isEmpty {
            guard record.name.lowercased() == service else { continue }
        } else {
            let labels = record.config["Labels"]
            let dockair =
                labels["com.dockair.compose.project"] != .null || labels["com.dockair.compose.service"] != .null
            let prefix = dockair ? "com.dockair.compose." : "com.docker.compose."
            guard labels[prefix + "project"].string.lowercased() == project,
                labels[prefix + "service"].string.lowercased() == service,
                labels["com.docker.compose.oneoff"].string.lowercased() != "true"
            else { continue }
        }
        let expected = Set(containerNetworkNames(record).map { snapshot.networks[$0]?["Name"].string ?? $0 })
        guard expected.allSatisfy({ $0 == "default" ? hasDefault : owned[$0]?.count == 1 }),
            let interfaces = discoveryAttachments(record, live[record.runtimeName], expected)
        else { continue }
        // Publish one reachable primary address per replica. A second private interface
        // is for inter-service traffic and should not give one replica extra DNS answers.
        let mode = record.config["HostConfig"]["NetworkMode"].string
        let primary = mode.isEmpty || mode == "bridge" ? "default" : (snapshot.networks[mode]?["Name"].string ?? mode)
        if let address = interfaces[primary] { addresses.insert(address) }
    }
    return addresses.sorted()
}

import Foundation

private let maximumEndpointLinks = 128

/// The peer's service identity survives recreation under its Compose container name.
struct ContainerServiceLink: Codable, Sendable, Equatable {
    let container: String
    let service: String
    let alias: String
}

func linkComposeIdentity(_ config: JSON) -> (project: String, service: String)? {
    let labels = config["Labels"]
    let prefix = labels["com.dockair.compose.project"] == .null ? "com.docker.compose." : "com.dockair.compose."
    let project = labels[prefix + "project"].string
    let service = labels[prefix + "service"].string
    return project.isEmpty || service.isEmpty ? nil : (project, service)
}

private func linkNames(_ value: String) throws -> (source: String, alias: String) {
    let parts = value.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 2, discoveryName(String(parts[0])) != nil,
        let alias = discoveryName(String(parts[1])), alias != serviceDNSReadyName,
        !parts[0].hasSuffix("."), !parts[1].hasSuffix(".")
    else { throw invalid("invalid container link: \(value)") }
    return (String(parts[0]), String(parts[1]))
}

func validateLinkConfiguration(_ config: JSON, enginePod: Bool) throws {
    let host = config["HostConfig"]["Links"].strings
    let endpoints = config["NetworkingConfig"]["EndpointsConfig"].object
    guard !host.isEmpty || endpoints.values.contains(where: { !$0["Links"].isEmpty }) else { return }
    guard !enginePod, endpoints.count == 1, let (network, endpoint) = endpoints.first,
        !["bridge", "default", "none", "dockair-default"].contains(network)
    else { throw unsupported("container links require one shared DockAir-managed network") }
    guard !host.isEmpty, host.sorted() == endpoint["Links"].strings.sorted() else {
        throw invalid("HostConfig.Links and endpoint Links must match")
    }
    guard host.count <= maximumEndpointLinks else { throw invalid("too many container links") }
    for value in host { _ = try linkNames(value) }
}

func resolveContainerLinks(_ config: JSON, network: String, snapshot: Snapshot) throws -> [ContainerServiceLink] {
    let entries = config["HostConfig"]["Links"].strings
    guard !entries.isEmpty else { return [] }
    guard let owner = linkComposeIdentity(config),
        let managed = snapshot.networks.values.first(where: { $0["Name"].string == network })
    else { throw unsupported("container links require Compose services on a DockAir-managed network") }
    let peers = Dictionary(grouping: snapshot.containers.values, by: \.name)
    return try entries.map { entry in
        let (name, alias) = try linkNames(entry)
        guard let records = peers[name], records.count == 1, let peer = records.first,
            let identity = linkComposeIdentity(peer.config), identity.project == owner.project,
            peer.config["Labels"]["com.docker.compose.oneoff"].string.lowercased() != "true",
            !containerNetworkNames(peer).isDisjoint(with: [network, managed["ID"].string])
        else { throw invalid("linked container \(name) must be a service in the same Compose project and network") }
        return ContainerServiceLink(container: name, service: identity.service, alias: alias.lowercased())
    }
}

struct ComposeServiceLink: Sendable {
    let service: String
    let alias: String
    let containers: [String]
}

func composeLinks(
    _ name: String, _ definition: JSON, project: String, services: [String: JSON], overrides: [String: Int]
)
    throws -> [ComposeServiceLink]
{
    try validateTypes(definition, stringArrays: ["links"])
    var remaining = maximumEndpointLinks
    return try definition["links"].strings.map { raw in
        let explicit = raw.contains(":") ? raw : raw + ":" + raw
        let (service, alias) = try linkNames(explicit)
        guard service != name, let peer = services[service] else {
            throw invalid("service \(name) links to a missing service or itself: \(service)")
        }
        let networks = definition["networks"].object.keys
        guard networks.count == 1, let network = networks.first, peer["networks"].object.keys.contains(network) else {
            throw unsupported("Compose service links require one shared managed network for the linking service")
        }
        let replicas = try replicaCount(service, peer, overriding: overrides[service])
        guard replicas <= remaining / 3 else { throw invalid("too many container links") }
        remaining -= replicas * 3
        let containers = (0..<replicas).map {
            peer["container_name"].optionalString ?? "\(project)-\(service)-\($0 + 1)"
        }
        return ComposeServiceLink(service: service, alias: alias, containers: containers)
    }
}

func applyComposeLinks(_ links: [ComposeServiceLink], project: String, index: Int, config: inout JSON) {
    guard !links.isEmpty else { return }
    // Compose's two numbered aliases use the subscriber's index, even when a provider is scaled.
    let entries = links.flatMap { link in
        let numbered = "\(link.service)-\(index)"
        return link.containers.flatMap { source in
            [link.alias, numbered, project + "-" + numbered].map { source + ":" + $0 }
        }
    }
    config["HostConfig"]["Links"] = .strings(entries)
    for network in config["NetworkingConfig"]["EndpointsConfig"].object.keys {
        config["NetworkingConfig"]["EndpointsConfig"][network]["Links"] = .strings(entries)
    }
}

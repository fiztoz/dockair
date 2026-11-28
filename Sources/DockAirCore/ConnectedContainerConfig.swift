import Foundation
import SystemPackage

/// Build the configuration for a never-started container without mutating its persisted record or native resource.
func connectedContainerConfig(_ record: ContainerRecord, network: JSON, endpoint: JSON, networks: [String: JSON])
    throws -> (config: JSON, primary: String)
{
    guard endpoint["Links"].isEmpty, record.config["HostConfig"]["Links"].isEmpty else {
        throw unsupported("network connect with container links")
    }
    let id = network["ID"].string
    let suppliedName = network["Name"].string
    let name = try nativeNetwork(suppliedName)
    if name == "default" {
        guard ["bridge", "default"].contains(suppliedName), id == "dockair-default" else {
            throw invalid("invalid built-in network identity")
        }
    } else {
        guard name != "none", !id.isEmpty, networks[id]?["ID"].string == id, networks[id]?["Name"].string == name else {
            throw unsupported("connecting to networks created outside DockAir")
        }
    }
    var config = record.config
    let primary = try resolveContainerNetwork(&config, networks: networks)
    guard primary != "none" else { throw conflict("a container with network mode none cannot join another network") }
    var endpoints = config["NetworkingConfig"]["EndpointsConfig"].object
    let primaryKey = primary == "default" ? "bridge" : primary
    if endpoints[primaryKey] == nil { endpoints[primaryKey] = [:] }
    let key = name == "default" ? "bridge" : name
    guard endpoints[key] == nil else { throw conflict("container already belongs to network \(key)") }
    endpoints[key] = endpoint == .null ? [:] : endpoint
    let value = JSON.object(endpoints)
    try validateContainerEndpoints(value)
    config["NetworkingConfig"] = ["EndpointsConfig": value]
    let resolved = try resolveContainerNetwork(&config, networks: networks)
    // Every supported new membership includes a managed network and therefore installs its resolver file.
    try validateServiceDNSMounts(record)
    return (config, resolved)
}

func validateServiceDNSMounts(_ record: ContainerRecord) throws {
    if discoveryName(record.name) == "dockair-dns-ready.invalid" { throw invalid("reserved container DNS name") }
    if record.mounts.contains(where: {
        ["/", "/etc", "/etc/resolv.conf"].contains(FilePath($0.destination).lexicallyNormalized().string)
    }) {
        throw unsupported("mounts over /etc or /etc/resolv.conf on a service DNS network")
    }
}

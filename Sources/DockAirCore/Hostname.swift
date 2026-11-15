import Foundation

/// Docker's `--hostname` (Compose `hostname:`). Apple names the guest after the first label of its
/// first attachment's hostname (`RuntimeService`), and requires attachment hostnames to be unique
/// across all containers (`AttachmentNameValidator`). A hostname is therefore carried as
/// `NAME.dockair-<id prefix>.`: the guest sees `NAME`, and two containers may share it, as under Docker.
/// Only single DNS labels fit, because the guest keeps just the first label.
func validateHostname(_ config: JSON) throws {
    if !config["Domainname"].isEmpty { throw unsupported("container domain names") }
    let name = config["Hostname"].string
    guard !name.isEmpty else { return }
    let bytes = Array(name.utf8)
    func alphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }
    guard bytes.count <= 63, let first = bytes.first, let last = bytes.last, alphanumeric(first), alphanumeric(last),
        bytes.allSatisfy({ alphanumeric($0) || $0 == 45 })
    else { throw unsupported("hostname \(name); hostnames must be one DNS label of letters, digits and hyphens") }
    // Without an attachment, Apple names the guest after the container ID.
    if config["HostConfig"]["NetworkMode"].string == "none" { throw unsupported("a hostname with network mode none") }
}

func attachmentHostname(_ record: ContainerRecord) -> String? {
    let name = record.config["Hostname"].string
    return name.isEmpty ? nil : "\(name).dockair-\(record.id.prefix(12))."
}

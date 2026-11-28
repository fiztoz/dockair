import ContainerAPIClient
import ContainerPersistence
import ContainerResource
import ContainerRuntimeClient
import ContainerizationError
import Foundation

extension NativeRuntime {
    public func stageNetworkReplacement(from previous: ContainerRecord, to next: ContainerRecord, primary: String)
        async throws
    {
        guard previous.id == next.id, previous.name == next.name, previous.created == next.created,
            previous.runtimeName != next.runtimeName, ManagedContainer.nameValid(next.runtimeName),
            try JSON.encode(previous.mounts) == JSON.encode(next.mounts)
        else { throw conflict("network replacement requires the same Docker container and mounts") }
        let current = try await checkedCreatedConfiguration(previous)
        let appRoot = try await ClientHealthCheck.ping(timeout: .seconds(10)).appRoot
        let source = try NetworkReplacementSource(appRoot: appRoot, record: previous, expected: current)
        let images = try await ClientImage.list()
        var candidate = try Self.networkReplacementConfiguration(
            current, from: previous, to: next, primary: primary, system: config)
        // Apple's snapshot API checks the reference and the descriptor together. A second
        // local tag for the identical descriptor is sufficient if the Docker tag moved.
        let matchingImages = images.filter { $0.descriptor == current.image.descriptor }
        guard
            let image = matchingImages.first(where: { $0.reference == current.image.reference }) ?? matchingImages.first
        else { throw conflict("the original container image descriptor has no remaining local reference") }
        candidate.image = image.description
        let initReference = try await replacementInitImage(source.configuration, images: images)
        try await verifyCreatedConfiguration(previous, matches: current)
        try source.verify()
        try Task.checkCancellation()
        try await client.create(
            configuration: candidate, options: source.configuration.options ?? .default,
            kernel: source.configuration.kernel, initImage: initReference, runtimeData: source.configuration.runtimeData
        )

        // The gateway holds an intent with both names before this method is entered. It
        // can recover a create whose XPC reply was lost, or discard an incomplete candidate.
        try await verifyCreatedConfiguration(next, matches: candidate)
        let target = try ArchiveInitialBundle(path: replacementBundlePath(appRoot, next))
        guard let targetConfig = target.configuration.containerConfiguration,
            try sameReplacementConfiguration(targetConfig, candidate),
            try JSON.encode(target.configuration.initialFilesystem)
                == JSON.encode(source.configuration.initialFilesystem),
            try JSON.encode(target.configuration.containerRootFilesystem)
                == JSON.encode(source.configuration.containerRootFilesystem)
        else { throw conflict("the staged container configuration or image snapshots changed") }

        if let root = source.modifiedRoot {
            let bundle = try target.stage(
                disk: root.disk, directory: root.workspace.directory, preservingBootFilesFrom: root.bundle)
            try await verifyCreatedConfiguration(previous, matches: current)
            try await verifyCreatedConfiguration(next, matches: candidate)
            try source.verify()
            try Task.checkCancellation()
            try target.publish(bundle)
        } else {
            try target.verify()
        }
        try await verifyCreatedConfiguration(previous, matches: current)
        try await verifyCreatedConfiguration(next, matches: candidate)
        try source.verify()
        try Task.checkCancellation()
    }

    private func replacementInitImage(_ original: RuntimeConfiguration, images: [ClientImage]) async throws -> String {
        // RuntimeConfiguration retains the actual init snapshot, including an opt-in guest.
        // Use the configured reference first, and find an identical local snapshot if it moved.
        let ordered =
            images.filter { $0.reference == config.vminit.image }
            + images.filter { $0.reference != config.vminit.image }
        for image in ordered {
            do {
                let snapshot = try await image.getSnapshot(platform: original.kernel.platform.ociPlatform())
                if snapshot.source == original.initialFilesystem.source { return image.reference }
            } catch let error as ContainerizationError where error.isCode(.notFound) {
                continue
            }
        }
        throw conflict("the original guest init snapshot has no remaining local image reference")
    }

    private func checkedCreatedConfiguration(_ record: ContainerRecord) async throws -> ContainerConfiguration {
        let snapshot = try await client.get(id: record.runtimeName)
        guard snapshot.id == record.runtimeName, snapshot.configuration.labels["io.dockair.id"] == record.id,
            snapshot.status == .stopped, snapshot.startedDate == nil, record.runID == nil,
            record.observedStart == nil, record.exitCode == nil, record.finishedAt == nil, !record.restartPending,
            record.restartCount == 0
        else { throw conflict("network changes require the original, never-started container") }
        return snapshot.configuration
    }

    private func verifyCreatedConfiguration(_ record: ContainerRecord, matches expected: ContainerConfiguration)
        async throws
    {
        let actual = try await checkedCreatedConfiguration(record)
        guard try sameReplacementConfiguration(actual, expected) else {
            throw conflict("container identity or configuration changed during network replacement")
        }
    }

    static func networkReplacementConfiguration(
        _ current: ContainerConfiguration, from previous: ContainerRecord, to next: ContainerRecord, primary: String,
        system: ContainerSystemConfig
    ) throws -> ContainerConfiguration {
        var candidate = current
        candidate.id = next.runtimeName
        candidate.creationDate = Date()
        if next.hasOnlyInternalNetworks {
            candidate.publishedPorts = []
        } else if previous.hasOnlyInternalNetworks {
            candidate.publishedPorts = try Parser.publishPorts(publishedPorts(next.config["HostConfig"]))
        }
        let networks = containerNetworkOrder(next, primary: primary)
        guard !networks.isEmpty, !networks.contains("none"), candidate.runtimeHandler == "container-runtime-linux"
        else {
            throw unsupported("pre-start network changes without a stock networked guest")
        }
        let guest = (current.networks.first?.options.hostname ?? current.id).split(separator: ".").first.map(
            String.init)
        guard let guest, !guest.isEmpty else { throw conflict("cannot determine original guest hostname") }
        let suffix = "dockair-" + newID().prefix(24)
        candidate.networks = try networks.enumerated().map { index, name in
            let options = current.networks.first { $0.network == name }?.options
            let key = name == "default" ? "bridge" : name
            let configuredMAC = try endpointMAC(next.config["NetworkingConfig"]["EndpointsConfig"][key])
            // Docker aliases are published by the network-scoped DockAir resolver. Explicit
            // Apple DNS registrations cannot be claimed by a second stopped configuration.
            guard options?.aliases.isEmpty != false else { throw unsupported("staging an Apple-native DNS alias") }
            return AttachmentConfiguration(
                network: name,
                options: .init(
                    hostname: "\(guest).\(suffix)-\(index).", macAddress: configuredMAC ?? options?.macAddress,
                    mtu: options?.mtu ?? 1280
                ))
        }
        if previous.serviceDNSPath != next.serviceDNSPath {
            if let previousPath = previous.serviceDNSPath {
                guard
                    candidate.mounts.contains(where: {
                        $0.destination == "/etc/resolv.conf" && $0.source == previousPath
                    })
                else { throw conflict("the previous service DNS mount changed") }
                candidate.mounts.removeAll { $0.destination == "/etc/resolv.conf" && $0.source == previousPath }
            }
            if let path = next.serviceDNSPath {
                guard !candidate.mounts.contains(where: { ["/etc", "/etc/resolv.conf"].contains($0.destination) })
                else {
                    throw unsupported("a service DNS mount overlapping /etc or /etc/resolv.conf")
                }
                candidate.mounts.append(.virtiofs(source: path, destination: "/etc/resolv.conf", options: ["ro"]))
                candidate.dns = nil
            } else {
                let host = next.config["HostConfig"]
                candidate.dns = Utility.dnsConfiguration(
                    from: Flags.DNS(
                        domain: nil, nameservers: host["Dns"].strings, options: host["DnsOptions"].strings,
                        searchDomains: host["DnsSearch"].strings),
                    defaults: system.container.dns, hostDomainFallback: system.dns.domain)
            }
        }
        return candidate
    }
}

private func replacementBundlePath(_ appRoot: URL, _ record: ContainerRecord) throws -> URL {
    let path = appRoot.appendingPathComponent("containers").appendingPathComponent(record.runtimeName)
    guard path.standardizedFileURL.path == path.resolvingSymlinksInPath().path else {
        throw conflict("network replacement bundle contains a symlink")
    }
    return path
}

private func sameReplacementConfiguration(_ actual: ContainerConfiguration, _ expected: ContainerConfiguration) throws
    -> Bool
{
    try actual.creationDate == expected.creationDate && JSON.encode(actual) == JSON.encode(expected)
}

private struct NetworkReplacementSource {
    struct ModifiedRoot {
        let disk: ArchiveDiskClone
        let workspace: ArchiveWorkspace
        let bundle: ContainerResource.Bundle
    }
    let configuration: RuntimeConfiguration
    let initial: ArchiveInitialBundle?
    let modifiedRoot: ModifiedRoot?

    init(appRoot: URL, record: ContainerRecord, expected: ContainerConfiguration) throws {
        let path = try replacementBundlePath(appRoot, record)
        let bundle = ContainerResource.Bundle(path: path)
        if FileManager.default.fileExists(atPath: bundle.filePath(for: "config.json").path) {
            let original = try bundle.configuration
            let filesystem = try bundle.containerRootfs
            guard try sameReplacementConfiguration(original, expected),
                case .block(format: "ext4", _, _) = filesystem.type,
                filesystem.source == bundle.containerRootfsBlock.path,
                try bundle.kernel.path.standardizedFileURL.path == bundle.filePath(for: "kernel.bin").path,
                [bundle.filePath(for: "kernel.bin"), bundle.filePath(for: "initfs.ext4")].allSatisfy({
                    $0.path == $0.resolvingSymlinksInPath().path
                })
            else { throw conflict("network replacement requires the original owned ext4 container bundle") }
            configuration = try RuntimeConfiguration.readRuntimeConfiguration(from: path)
            initial = nil
            // The archive exchange needs both bundles on the native store's APFS volume.
            // The temporary directory is outside the containers directory that Apple enumerates.
            let workspace = try ArchiveWorkspace(parent: appRoot.path)
            let disk = try ArchiveDiskClone(
                original: filesystem.source, cloned: workspace.directory + "/rootfs.ext4",
                operation: "pre-start network changes")
            modifiedRoot = ModifiedRoot(disk: disk, workspace: workspace, bundle: bundle)
        } else {
            let initial = try ArchiveInitialBundle(path: path)
            configuration = initial.configuration
            self.initial = initial
            modifiedRoot = nil
        }
        guard configuration.path.standardizedFileURL.path == path.standardizedFileURL.path,
            let original = configuration.containerConfiguration, try sameReplacementConfiguration(original, expected),
            configuration.options?.rootFsOverride == nil
        else { throw conflict("the original runtime configuration changed") }
    }

    func verify() throws {
        try initial?.verify()
        try modifiedRoot?.disk.verify()
    }
}

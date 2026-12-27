import ContainerAPIClient
import ContainerizationOCI
import Darwin
import Foundation

extension KubernetesRuntime {
    struct Image: Sendable, Equatable {
        let reference: String
        /// The config digest, which is also the image's ID in Kubernetes.
        let id: String
    }

    /// Writes the linux/arm64 part of local images to one OCI archive. The node runs nothing else.
    static func exportImages(_ names: [String], to archive: String) async throws -> [Image] {
        let config = try await ClientHealthCheck.loadContainerSystemConfig()
        let platform = try Platform(from: "linux/arm64")
        let stored = try await ClientImage.list()
        var selected: [ClientImage] = []
        var result: [Image] = []
        for name in names {
            let image = try storedImage(name, in: stored, config: config)
            guard !result.contains(where: { $0.reference == image.reference }) else { continue }
            // An archive can store a name without its registry; Kubernetes looks up only full names.
            let canonical = try canonicalImageReference(image.reference)
            guard image.reference == canonical else {
                throw invalid("\(name) is stored without its full name; run docker tag \(name) \(canonical) first")
            }
            guard let manifest = try? await image.manifest(for: platform) else {
                let platforms = (try? await image.index().runnablePlatforms.map(\.description)) ?? []
                throw invalid(
                    "\(name) has no local linux/arm64 content, which the cluster needs"
                        + (platforms.isEmpty ? "" : " (it lists \(platforms.joined(separator: ", ")))"))
            }
            selected.append(image)
            result.append(Image(reference: image.reference, id: manifest.config.digest))
        }
        try await saveStoredImages(selected, to: archive, platform: platform)
        return result
    }
}

extension Kubernetes {
    /// Copies local images into the cluster node, so pods can run them without a registry.
    ///
    /// Takes no lock: the native name is never reused, so an import can only reach the verified cluster,
    /// and a concurrent `delete` just makes it fail.
    public func load(_ name: String, images names: [String]) async throws -> String {
        guard !names.isEmpty else { throw invalid("name at least one image to load") }
        for name in names {
            try checkSaveName(name)
            // The archive holds one platform, so its index digest differs from the local one.
            guard !isDigestOnlyImageReference(name), !name.contains("@") else {
                throw invalid("load \(name) by name and tag; Kubernetes cannot find a loaded image by digest")
            }
        }
        try prepare()
        let record = try record(name)
        let inventory = try await runtime.inventory()
        let state = record.state(inventory)
        guard record.owned(inventory), state == "running" else {
            throw conflict("cannot load images into \(name): \(state)")
        }
        let workspace = try ArchiveWorkspace(parent: directory.path)
        let archive = workspace.directory + "/images.tar"
        let images = try await runtime.exportImages(names, archive)
        let input = try FileHandle(forReadingFrom: URL(fileURLWithPath: archive))
        defer { try? input.close() }
        // The open descriptor keeps the data. A load killed from here on leaves no archive behind.
        unlink(archive)
        for nodeID in record.nodeIDs {
            try Task.checkCancellation()
            // Export and each import can be slow. Never hand a host archive to a replacement node.
            let live = try await runtime.inventory()
            guard record.owned(live), live.clusters[record.id]?.state == "running" else {
                throw conflict("cluster changed while loading images into \(name)")
            }
            try input.seek(toOffset: 0)
            try await runtime.importImages(input, nodeID, record.root)
            try await verifyImages(images, nodeID: nodeID, root: record.root)
            // containerd does not flush unpacked layers. After a power loss it would still list the image,
            // but run its empty files.
            try await runtime.sync(nodeID, record.root)
        }
        var lines = images.map { "Loaded \($0.reference) into \(name)" }
        if images.contains(where: { $0.reference.hasSuffix(":latest") }) {
            lines.append(
                "Kubernetes pulls :latest images from a registry unless the container sets imagePullPolicy: IfNotPresent"
            )
        }
        return lines.joined(separator: "\n")
    }

    private func verifyImages(_ images: [KubernetesRuntime.Image], nodeID: String, root: String) async throws {
        for image in images {
            var found: String?
            // containerd tells its Kubernetes image store about new images asynchronously.
            for attempt in 0..<10 where found != image.id {
                if attempt > 0 { try await Task.sleep(for: .milliseconds(300)) }
                found = try await runtime.imageID(image.reference, nodeID, root)
            }
            guard found == image.id else {
                throw conflict(
                    "\(nodeID) does not have the expected \(image.reference); it may have changed. Load it again")
            }
        }
    }
}

import ContainerAPIClient
import ContainerPersistence
import Foundation

/// Unpack the exact local image selected by the pod host into Apple's default snapshot store.
public func unpackPodImage(store: String, reference: String, rootDigest: String, manifestDigest: String) async throws {
    let appRoot = try await ClientHealthCheck.ping(timeout: .seconds(10)).appRoot
    let stockRoot = PathUtils.BaseConfigPath.appRoot.basePath(env: [:]).string
    guard store == stockRoot, appRoot.resolvingSymlinksInPath().path == stockRoot else {
        throw conflict("pod image unpack requires the default Apple Container store")
    }
    let images = try await ClientImage.list()
    guard let image = images.first(where: { $0.reference == reference && $0.digest == rootDigest })
    else {
        throw conflict("local image reference changed before unpack: \(reference)")
    }
    let matches = try await image.index().manifests.filter {
        $0.platform?.os == "linux" && $0.platform?.architecture == "arm64"
    }
    guard matches.count == 1, let manifest = matches.first, manifest.digest == manifestDigest,
        let platform = manifest.platform
    else {
        throw conflict("local linux/arm64 manifest changed before unpack: \(reference)")
    }
    // The service checks this ClientImage's reference and descriptor again when handling the unpack RPC.
    try await image.unpack(platform: platform)
}

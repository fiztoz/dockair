import ContainerAPIClient
import ContainerImagesServiceClient
import ContainerPersistence
import ContainerXPC
import ContainerizationOCI
import Foundation

/// The image stored under exactly this reference.
///
/// `ClientImage.get` and `ClientImage.save` first match the name annotation that an archive leaves on
/// an image (upstream ClientImage.swift:226–248). `docker tag` copies that annotation, so after
/// `a` is loaded, tagged `b` and replaced, Apple's lookup for `a` still returns `b`.
func storedImage(
    _ reference: String, in images: [ClientImage], config: ContainerSystemConfig
) throws -> ClientImage {
    func normalized(_ name: String) -> String? {
        try? ClientImage.normalizeReference(name, containerSystemConfig: config)
    }
    // A dangling image is stored under its digest, which has no normalized form. An archive can store
    // a name without its registry.
    if let name = normalized(reference), let match = images.first(where: { $0.reference == name }) { return match }
    if let match = images.first(where: { $0.reference == reference }) { return match }
    if let name = normalized(reference), let match = images.first(where: { normalized($0.reference) == name }) {
        return match
    }
    throw missingImage(reference)
}

/// `ClientImage.save` for images that are already resolved.
func saveStoredImages(_ images: [ClientImage], to archive: String, platform: Platform?) async throws {
    let request = XPCMessage(route: ImagesServiceXPCRoute.imageSave)
    request.set(key: ImagesServiceXPCKeys.imageDescriptions, value: try JSONEncoder().encode(images.map(\.description)))
    request.set(key: ImagesServiceXPCKeys.filePath, value: archive)
    if let platform { request.set(key: ImagesServiceXPCKeys.ociPlatform, value: try JSONEncoder().encode(platform)) }
    try await XPCClient(service: "com.apple.container.core.container-core-images").send(request)
}

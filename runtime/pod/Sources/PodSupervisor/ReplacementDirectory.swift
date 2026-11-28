import Containerization
import Foundation
@preconcurrency import Virtualization

/// A rebuilt workload gets its own tags, so withdrawing its grants never changes a
/// sibling's tag, read-only mode, or mapping for the same host directory.
struct ReplacementDirectory: Sendable {
    let mount: Configuration.Attachment
    let tag: String

    func filesystem(for candidate: Mount) throws -> AttachedFilesystem {
        let options: Set<String> = mount.readOnly ? ["nodev", "ro"] : ["nodev"]
        try require(
            candidate.source == mount.source && candidate.destination == mount.destination
                && Set(candidate.options) == options, "unexpected replacement share or access mode")
        return AttachedFilesystem(
            type: "virtiofs", source: tag, destination: mount.destination, options: candidate.options)
    }

    static func update(on instance: VZVirtualMachineInstance, grants: [ReplacementDirectory], adding: Bool) throws {
        guard !grants.isEmpty else { return }
        try instance.vmQueue.sync {
            guard
                let device = instance.vzVirtualMachine.directorySharingDevices.compactMap({
                    $0 as? VZVirtioFileSystemDevice
                })
                .first(where: { $0.tag == "virtiofs" }), let original = device.share as? VZMultipleDirectoryShare
            else { throw Failure("missing running unified VirtioFS share") }
            var directories = original.directories
            for grant in grants {
                if adding {
                    try grant.mount.verifyDirectoryIdentity()
                    try require(directories[grant.tag] == nil, "replacement VirtioFS tag is already in use")
                    directories[grant.tag] = VZSharedDirectory(
                        url: URL(fileURLWithPath: grant.mount.source),
                        readOnly: grant.mount.readOnly)
                } else {
                    guard let current = directories[grant.tag], current.url.path == grant.mount.source,
                        current.isReadOnly == grant.mount.readOnly
                    else { throw Failure("live VirtioFS grant no longer belongs to the retired member") }
                    directories.removeValue(forKey: grant.tag)
                }
            }
            device.share = VZMultipleDirectoryShare(directories: directories)
            do {
                guard let applied = device.share as? VZMultipleDirectoryShare else {
                    throw Failure("VirtioFS update failed")
                }
                for grant in grants {
                    if adding {
                        try grant.mount.verifyDirectoryIdentity()
                        let entry = applied.directories[grant.tag]
                        try require(
                            entry?.url.path == grant.mount.source && entry?.isReadOnly == grant.mount.readOnly,
                            "VirtioFS did not install the intended directory grant")
                    } else {
                        try require(
                            applied.directories[grant.tag] == nil, "VirtioFS retained a retired directory grant")
                    }
                }
            } catch {
                device.share = original
                throw error
            }
        }
    }
}

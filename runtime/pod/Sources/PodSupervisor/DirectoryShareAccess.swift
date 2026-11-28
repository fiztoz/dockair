import Containerization
import ContainerizationExtras
import Foundation
import Virtualization

/// One VM exports each host directory once. LinuxPod separately applies each member's OCI bind options.
struct DirectoryShareAccess: VZInstanceExtension {
    func configureVZ(
        _ config: inout VZVirtualMachineConfiguration,
        allocator: any AddressAllocator<Character>, storageDeviceCount: Int, mountsByID: [String: [Mount]]
    ) throws {
        var readers = Set<String>()
        var writers = Set<String>()
        for mounts in mountsByID.values {
            for mount in mounts {
                guard case .virtiofs = mount.runtimeOptions else { continue }
                let path = URL(fileURLWithPath: mount.source).resolvingSymlinksInPath().path
                if mount.options.contains("ro") { readers.insert(path) } else { writers.insert(path) }
            }
        }
        let mixed = readers.intersection(writers)
        guard !mixed.isEmpty else { return }
        // The SDK assigns the permission of the last mount visited. A read-only sibling can
        // therefore prevent writes from a writable member. Only promote shares with a writer.
        for case let device as VZVirtioFileSystemDeviceConfiguration in config.directorySharingDevices
        where device.tag == "virtiofs" {
            guard let share = device.share as? VZMultipleDirectoryShare else {
                throw Failure("expected a unified VirtioFS directory share")
            }
            var directories = share.directories
            for (tag, entry) in share.directories
            where entry.isReadOnly && mixed.contains(entry.url.resolvingSymlinksInPath().path) {
                directories[tag] = VZSharedDirectory(url: entry.url, readOnly: false)
            }
            device.share = VZMultipleDirectoryShare(directories: directories)
        }
    }
}

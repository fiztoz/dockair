import ContainerResource
import Containerization
import Darwin
import Foundation

/// Choose the host share's access without changing the access flags of its guest destinations.
func nativeShareMounts(_ requested: [Filesystem], ownershipBinds: [ResolvedMount] = []) throws -> [Filesystem] {
    guard requested.count > 1 || !ownershipBinds.isEmpty else { return requested }
    var mounts = requested
    let eligible = Dictionary(
        ownershipBinds.filter { $0.type == "bind" && $0.filesystem == nil }.map { ($0.destination, $0.source) },
        uniquingKeysWith: { first, _ in first })
    var directories: [String: [Int]] = [:]
    var fileParents: [String: [Int]] = [:]
    for (index, mount) in mounts.enumerated() where mount.isVirtiofs {
        let source = URL(fileURLWithPath: mount.source).resolvingSymlinksInPath()
        var info = stat()
        guard stat(source.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        switch info.st_mode & S_IFMT {
        case S_IFSOCK: continue  // The runtime forwards this socket independently of VirtioFS.
        case S_IFDIR:
            directories[source.path, default: []].append(index)
            if let bind = eligible[mount.destination],
                URL(fileURLWithPath: bind).resolvingSymlinksInPath().path == source.path
            {
                // Consumed by the selected guest's vmexec launcher before the stock mount call.
                mounts[index].options.append("x-dockair.bind-ownership")
            }
        default: fileParents[source.deletingLastPathComponent().path, default: []].append(index)
        }
    }
    var ordered = mounts
    for (path, indices) in directories.sorted(by: { $0.key < $1.key }) {
        if let files = fileParents[path] {
            // Apple's FileMountContext already exports this exact directory as the holding share for its files,
            // then filters every VirtioFS mount with that tag out of the OCI spec. Bind its existing root back at
            // each requested directory destination. Leave file names and file binds to the stock runtime.
            // Apple's tmpfs case carries guest-only mounts. Its mounter uses the bind flag to select MS_BIND,
            // for which Linux ignores the filesystem type.
            let tag = try Containerization.Mount.share(source: path, destination: "/").tagHash
            for index in indices {
                let mount = mounts[index]
                ordered[index] = Filesystem(
                    type: .tmpfs, source: "/run/virtiofs/" + tag, destination: mount.destination,
                    options: ["bind"] + mount.options)
            }
            if files.allSatisfy({ mounts[$0].options.readonly }),
                let writable = indices.first(where: { !mounts[$0].options.readonly })
            {
                // VZ uses the last export's host-side mode. The SDK filters this tagged directory from the
                // guest mount list; the guest-only bind above supplies its original destination and access.
                ordered.append(mounts[writable])
            }
            continue
        }
        // VZMultipleDirectoryShare uses the last mount's mode for a repeated directory.
        if let last = indices.last, mounts[last].options.readonly,
            let writable = indices.first(where: { !mounts[$0].options.readonly })
        {
            ordered.swapAt(last, writable)
        }
    }
    // Single-file mounts from the same host parent share the first file's host mode.
    // Apple still installs each workload bind with its own requested read-only flag.
    for indices in fileParents.values {
        if let first = indices.first, mounts[first].options.readonly,
            let writable = indices.first(where: { !mounts[$0].options.readonly })
        {
            ordered.swapAt(first, writable)
        }
    }
    return ordered
}

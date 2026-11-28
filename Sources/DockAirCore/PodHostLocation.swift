import Foundation

/// The installer places the host beside the versioned CLI. Resolve the entry-point
/// symlink before looking up either a packaged host or a source checkout.
public func podHostLocation(executable: URL, override: String?) throws -> String {
    let files = FileManager.default
    func readable(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            && files.isReadableFile(atPath: url.path)
    }
    if let override {
        guard override.hasPrefix("/"), readable(URL(fileURLWithPath: override)) else {
            throw APIError(503, "DOCKAIR_POD_HOST must be an absolute path to a readable host.py file")
        }
        return override
    }
    let directory = executable.resolvingSymlinksInPath().deletingLastPathComponent()
    let bundle = directory.appendingPathComponent("dockair-pod")
    let bundledHost = bundle.appendingPathComponent("host.py")
    if readable(bundledHost) { return bundledHost.path }
    if files.fileExists(atPath: bundle.path) {
        throw APIError(503, "the opt-in LinuxPod bundle is incomplete: missing readable host.py")
    }
    // Source builds and older prefix-wide installs expose dockair in bin/.
    if directory.lastPathComponent == "bin" {
        let prefix = directory.deletingLastPathComponent()
        for component in ["libexec/dockair-pod/host.py", "runtime/pod/host.py"] {
            let host = prefix.appendingPathComponent(component)
            if readable(host) { return host.path }
        }
    } else if directory.deletingLastPathComponent().lastPathComponent == "dockair",
        directory.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "libexec"
    {
        let libexec = directory.deletingLastPathComponent().deletingLastPathComponent()
        let host = libexec.appendingPathComponent("dockair-pod/host.py")
        if readable(host) { return host.path }
    }
    throw APIError(503, "install DockAir with --with-pod or set DOCKAIR_POD_HOST to an absolute host.py path")
}

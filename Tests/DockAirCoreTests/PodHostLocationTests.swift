import Foundation
import Testing

@testable import DockAirCore

@Test func podHostFollowsInstalledBinaryAndHonorsExplicitOverride() throws {
    let files = FileManager.default
    let root = URL(fileURLWithPath: try temporaryDirectory()).resolvingSymlinksInPath()
    defer { try? files.removeItem(at: root) }
    func write(_ path: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        return url
    }
    let first = try write("libexec/dockair/first/dockair")
    let second = try write("libexec/dockair/second/dockair")
    let firstHost = try write("libexec/dockair/first/dockair-pod/host.py")
    let secondHost = try write("libexec/dockair/second/dockair-pod/host.py")
    let sourceHost = try write("runtime/pod/host.py")
    let publicBin = root.appendingPathComponent("bin/dockair")
    try files.createDirectory(at: publicBin.deletingLastPathComponent(), withIntermediateDirectories: true)
    try files.createSymbolicLink(at: publicBin, withDestinationURL: first)
    #expect(try podHostLocation(executable: publicBin, override: nil) == firstHost.path)
    try files.removeItem(at: publicBin)
    try files.createSymbolicLink(at: publicBin, withDestinationURL: second)
    #expect(try podHostLocation(executable: publicBin, override: nil) == secondHost.path)
    #expect(try podHostLocation(executable: first, override: nil) == firstHost.path)
    #expect(try podHostLocation(executable: publicBin, override: sourceHost.path) == sourceHost.path)
    for invalid in ["relative/host.py", root.path, root.appendingPathComponent("missing").path] {
        #expect(throws: APIError.self) { try podHostLocation(executable: publicBin, override: invalid) }
    }
    _ = try write("libexec/dockair-pod/host.py")
    try files.removeItem(at: secondHost)
    #expect(throws: APIError.self) { try podHostLocation(executable: publicBin, override: nil) }
    let checkout = try write("checkout/bin/dockair")
    let checkoutHost = try write("checkout/runtime/pod/host.py")
    #expect(try podHostLocation(executable: checkout, override: nil) == checkoutHost.path)
}

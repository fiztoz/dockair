import Darwin
import Foundation
import Testing

@testable import DockAirCore

@Test func hostDNSResolverAcceptsOnlyExplicitReservedSubdomains() throws {
    #expect(try hostDNSZone("PROJECT.DockAir.TEST.") == "project.dockair.test")
    #expect(try hostDNSZone("a-b.2.test") == "a-b.2.test")
    let label = String(repeating: "a", count: 63)
    let longest = [label, label, label, String(repeating: "a", count: 56), "test"].joined(separator: ".")
    #expect(try hostDNSZone(longest) == longest)
    for invalid in [
        "test", ".test", "dockair.local", "foo.example.com", "a_.test", "a..test", "-a.test", "a-.test",
        "dóc.test", "K.test", "../zone.test", "a.test..", label + "a.test", "a" + longest,
    ] {
        #expect(throws: APIError.self) { try hostDNSZone(invalid) }
    }
}

@Test func hostDNSResolverInstallsChecksAndRemovesOnlyItsExactFile() throws {
    let root = try temporaryDirectory()
    let fm = FileManager.default
    defer { try? fm.removeItem(atPath: root) }
    let directory = URL(fileURLWithPath: root + "/resolver")
    let file = directory.appendingPathComponent("dockair.test")
    func configure(_ action: HostDNSResolverAction, port: Int = 15353, zone: String = "DockAir.test.") throws -> Bool {
        try configureHostDNSResolver(action, zone: zone, port: port, directory: directory, owner: geteuid())
    }
    #expect(try !configure(.status))
    #expect(try !configure(.remove))
    #expect(!fm.fileExists(atPath: directory.path))
    #expect(throws: APIError.self) { try configure(.install, port: 0) }
    #expect(throws: APIError.self) { try configure(.install, port: 65536) }
    #expect(try configure(.install))
    let original = try Data(contentsOf: file)
    #expect(
        String(decoding: original, as: UTF8.self).hasSuffix("domain dockair.test\nnameserver 127.0.0.1\nport 15353\n"))
    #expect(try configure(.install))
    #expect(try configure(.status))
    for action: HostDNSResolverAction in [.install, .remove, .status] {
        #expect(throws: APIError.self) { try configure(action, port: 1053) }
    }
    #expect(try Data(contentsOf: file) == original)
    #expect(try configure(.install, zone: "other.test"))
    let sibling = directory.appendingPathComponent("other.test")
    let siblingData = try Data(contentsOf: sibling)
    #expect(try !configure(.remove))
    #expect(!fm.fileExists(atPath: file.path))
    #expect(try Data(contentsOf: sibling) == siblingData)
    #expect(try configure(.install, port: 1053))
    #expect(try !configure(.remove, port: 1053))
    #expect(try !configure(.remove, zone: "other.test"))
    #expect(try fm.contentsOfDirectory(atPath: directory.path).isEmpty)
}

@Test func hostDNSResolverPreservesForeignAndAppleRegistrations() throws {
    let root = try temporaryDirectory()
    let fm = FileManager.default
    defer { try? fm.removeItem(atPath: root) }
    let directory = URL(fileURLWithPath: root + "/resolver")
    try privateDirectory(directory.path)
    let zone = "dev.test"
    let target = directory.appendingPathComponent(zone)
    let apple = directory.appendingPathComponent("containerization." + zone)
    func configure(_ action: HostDNSResolverAction) throws -> Bool {
        try configureHostDNSResolver(action, zone: zone, port: 1053, directory: directory, owner: geteuid())
    }
    try Data("Apple resolver".utf8).write(to: apple)
    #expect(throws: APIError.self) { try configure(.install) }
    #expect(try !configure(.remove))
    #expect(try Data(contentsOf: apple) == Data("Apple resolver".utf8))
    try fm.removeItem(at: apple)
    #expect(try configure(.install))
    // If Apple subsequently registers the same zone, DockAir can still clean up its own file.
    try Data("Apple resolver".utf8).write(to: apple)
    #expect(throws: APIError.self) { try configure(.status) }
    #expect(try !configure(.remove))
    #expect(try Data(contentsOf: apple) == Data("Apple resolver".utf8))
    try fm.removeItem(at: apple)
    #expect(try configure(.install))
    let managed = try Data(contentsOf: target)
    let foreign = URL(fileURLWithPath: root + "/foreign")
    try managed.write(to: foreign)
    try fm.removeItem(at: target)
    try fm.moveItem(at: foreign, to: target)
    for action: HostDNSResolverAction in [.install, .remove, .status] {
        #expect(throws: APIError.self) { try configure(action) }
    }
    #expect(try Data(contentsOf: target) == managed)
    try fm.removeItem(at: target)
    let existing = Data("domain dev.test\nnameserver 127.0.0.1\nport 1053\n".utf8)
    try existing.write(to: foreign)
    try fm.createSymbolicLink(at: target, withDestinationURL: foreign)
    #expect(throws: APIError.self) { try configure(.install) }
    #expect(throws: APIError.self) { try configure(.remove) }
    #expect(try Data(contentsOf: foreign) == existing)
    try fm.removeItem(at: target)
    try fm.removeItem(at: directory)
    try fm.createSymbolicLink(at: directory, withDestinationURL: URL(fileURLWithPath: root))
    #expect(throws: (any Error).self) { try configure(.install) }
    #expect(!fm.fileExists(atPath: root + "/" + zone))
}

@Test func hostDNSResolverChecksDirectoryOwnershipAndWriteAccess() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let directory = URL(fileURLWithPath: root + "/resolver")
    let owner = geteuid()
    #expect(throws: APIError.self) {
        try configureHostDNSResolver(
            .install, zone: "a.test", port: 5354, directory: directory, owner: owner == 0 ? 1 : 0)
    }
    try privateDirectory(directory.path)
    #expect(chmod(directory.path, 0o777) == 0)
    #expect(throws: APIError.self) {
        try configureHostDNSResolver(.install, zone: "a.test", port: 5354, directory: directory, owner: owner)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
}

@Test func hostDNSResolverDetectsExplicitDomainInDifferentlyNamedFile() throws {
    let root = try temporaryDirectory()
    let fm = FileManager.default
    defer { try? fm.removeItem(atPath: root) }
    let directory = URL(fileURLWithPath: root + "/resolver")
    try privateDirectory(directory.path)
    func configure(_ action: HostDNSResolverAction) throws -> Bool {
        try configureHostDNSResolver(action, zone: "team.test", port: 5354, directory: directory, owner: geteuid())
    }
    let foreign = directory.appendingPathComponent("vpn-config")
    let contents = Data("# \(String(repeating: "x", count: 10000))\nDOMAIN\tTeAm.TeSt.\nnameserver 192.0.2.1\n".utf8)
    try contents.write(to: foreign)
    #expect(throws: APIError.self) { try configure(.install) }
    #expect(throws: APIError.self) { try configure(.status) }
    try Data("domain test\nnameserver 192.0.2.2\n".utf8).write(to: foreign)
    let outside = URL(fileURLWithPath: root + "/outside")
    try contents.write(to: outside)
    try fm.createSymbolicLink(at: directory.appendingPathComponent("link"), withDestinationURL: outside)
    #expect(mkfifo(directory.appendingPathComponent("fifo").path, 0o600) == 0)
    #expect(try configure(.install))
    #expect(try configure(.status))
    try contents.write(to: foreign)
    #expect(throws: APIError.self) { try configure(.status) }
    #expect(try !configure(.remove))
    #expect(try Data(contentsOf: foreign) == contents)
    #expect(try Data(contentsOf: outside) == contents)
}

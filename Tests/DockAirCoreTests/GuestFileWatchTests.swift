import Darwin
import Foundation
import Testing

@testable import DockAirCore

@Test func guestMirrorTracksRenameEditAndDeletionWithoutFollowingSymlinks() throws {
    let root = URL(fileURLWithPath: try temporaryDirectory())
    defer { try? FileManager.default.removeItem(at: root) }
    let fd = open(root.path, O_RDONLY | O_DIRECTORY)
    try #require(fd >= 0)
    defer { close(fd) }
    let before = try mirrorSnapshot(fd)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: false)
    let original = root.appendingPathComponent("sub/original")
    let renamed = root.appendingPathComponent("sub/renamed")
    try Data("first".utf8).write(to: original)
    try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("ignored"), withDestinationURL: root)
    let initial = try mirrorSnapshot(fd)
    #expect(mirrorChanges(from: before, to: initial).map { $0["op"].string } == ["mkdir", "put"])
    try FileManager.default.moveItem(at: original, to: renamed)
    let moved = try mirrorSnapshot(fd)
    #expect(mirrorChanges(from: initial, to: moved) == [["op": "rename", "path": "sub/original", "to": "sub/renamed"]])
    try Data("second".utf8).write(to: renamed, options: .atomic)
    let edited = try mirrorSnapshot(fd)
    #expect(mirrorChanges(from: moved, to: edited).map { $0["op"].string } == ["put"])
    try FileManager.default.removeItem(at: renamed)
    #expect(try mirrorChanges(from: edited, to: mirrorSnapshot(fd)) == [["op": "remove", "path": "sub/renamed"]])
}

@Test func guestMirrorFileMovedAndReplacedByDirectory() {
    let file = MirrorEntry(device: 1, inode: 2, data: Data([1]))
    let dir = MirrorEntry(device: 1, inode: 3, data: nil)
    let changes = mirrorChanges(from: ["one": file], to: ["one": dir, "two": file])
    #expect(changes.map { $0["op"].string } == ["remove", "mkdir", "put"])
    #expect(changes.map { $0["path"].string } == ["one", "one", "two"])
}

import Foundation
import Testing

@testable import DockAirCore

@Test func composeWatchEventRootsUseThePhysicalMacOSPathEvenBeforeAFileExists() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let abbreviated = "/tmp/" + (directory as NSString).lastPathComponent
    let physical = "/private/tmp/" + (directory as NSString).lastPathComponent
    #expect(try physicalComposeWatchPath(abbreviated) == physical)
    #expect(try physicalComposeWatchPath(abbreviated + "/future/file") == physical + "/future/file")
}

@Test func composeWatchTracksAtomicWritesAndFileDirectorySwapsWithoutReadingIgnoredTrees() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let config: JSON = [
        "name": "dev",
        "services": [
            "app": [
                "image": "alpine", "network_mode": "none",
                "develop": [
                    "watch": [
                        ["path": .string(root), "target": "/app", "action": "sync", "ignore": ["cache"]]
                    ]
                ],
            ]
        ],
    ]
    let rule = try #require(try ComposeProject(config: config.data()).services.first?.watch.first)
    let source = URL(fileURLWithPath: root).appendingPathComponent("active")
    let cache = URL(fileURLWithPath: root).appendingPathComponent("cache")
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    try Data("x".utf8).write(to: source)
    try FileManager.default.createSymbolicLink(atPath: root + "/escape", withDestinationPath: "/")
    let first = try composeWatchSnapshot(rule)
    #expect(first.keys.sorted() == ["", "active"])
    try Data("hidden".utf8).write(to: cache.appendingPathComponent("one"))
    #expect(try composeWatchSnapshot(rule) == first)
    try Data("y".utf8).write(to: source, options: .atomic)
    let written = try composeWatchSnapshot(rule)
    #expect(ComposeWatchDelta(from: first, to: written).changed == ["active"])
    try FileManager.default.removeItem(at: source)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    try Data("child".utf8).write(to: source.appendingPathComponent("child"))
    let directory = try composeWatchSnapshot(rule)
    let replaced = ComposeWatchDelta(from: written, to: directory)
    #expect(replaced.removedFiles == ["active"] && replaced.changed == ["active", "active/child"])
    let reversed = ComposeWatchDelta(from: directory, to: written)
    #expect(reversed.removedFiles == ["active/child"] && reversed.removedDirectories == ["active"])
}

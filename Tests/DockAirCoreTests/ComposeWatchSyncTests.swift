import Darwin
import Foundation
import Testing

@testable import DockAirCore

private func applyWatchBatch(
    source: String, target: String, changed: [String] = [], removed: [String] = [], removedDirectories: [String] = [],
    matches: (String, Bool) -> Bool = { _, _ in true }
) async throws {
    guard
        let batch = try await ComposeWatchSyncBatch.prepare(
            source: source, target: target, changed: changed, removedFiles: removed,
            removedDirectories: removedDirectories,
            matches: matches)
    else { return }
    let input = try FileHandle(forReadingFrom: URL(fileURLWithPath: batch.archive))
    defer {
        try? input.close()
        withExtendedLifetime(batch) {}
    }
    _ = try await ProcessRunner(binary: "/bin/sh", environment: ["PATH": "/usr/bin:/bin"]).checked(
        ["-c", composeWatchGuestScript], stdin: input)
}

@Test func composeWatchSyncTransfersBinaryFilesAndPreservesIgnoredChildren() async throws {
    let dir = try temporaryDirectory()
    let fm = FileManager.default
    defer { try? fm.removeItem(atPath: dir) }
    let source = dir + "/host"
    let target = dir + "/guest target"
    let oddName = "sub/-$' [a]*\n"
    let original = Data([0, 255, 1, 10, 13])
    try privateDirectory(source + "/sub")
    try privateDirectory(target + "/sub")
    func file(_ root: String, _ relative: String) -> URL { URL(fileURLWithPath: root + "/" + relative) }
    try original.write(to: file(source, oddName))
    #expect(chmod(file(source, oddName).path, 0o751) == 0)
    let ignored = "sub/.ignored"
    try Data("host".utf8).write(to: file(source, ignored))
    try Data("guest".utf8).write(to: file(target, ignored))
    try await applyWatchBatch(
        source: source, target: target, changed: [oddName, ignored, "sub", ""], matches: { path, _ in path != ignored })
    #expect(try Data(contentsOf: file(target, oddName)) == original)
    #expect(try Data(contentsOf: file(target, ignored)) == Data("guest".utf8))
    var info = stat()
    #expect(lstat(file(target, oddName).path, &info) == 0)
    #expect(info.st_uid == getuid())
    #expect(info.st_mode & 0o777 == 0o751)

    // Replacing the selected name never rewrites another guest-only hardlink to its former inode.
    #expect(link(file(target, oddName).path, file(target, "keep").path) == 0)
    try Data("updated".utf8).write(to: file(source, oddName))
    try await applyWatchBatch(source: source, target: target, changed: [oddName])
    #expect(try Data(contentsOf: file(target, oddName)) == Data("updated".utf8))
    #expect(try Data(contentsOf: file(target, "keep")) == original)

    try fm.moveItem(at: file(source, oddName), to: file(source, "renamed"))
    try fm.removeItem(atPath: source + "/sub")
    try await applyWatchBatch(
        source: source, target: target, changed: ["renamed"], removed: [ignored, oddName],
        removedDirectories: ["sub"], matches: { path, _ in path != ignored })
    #expect(!fm.fileExists(atPath: file(target, oddName).path))
    #expect(try Data(contentsOf: file(target, "renamed")) == Data("updated".utf8))
    #expect(try Data(contentsOf: file(target, ignored)) == Data("guest".utf8))
}

@Test func composeWatchSyncHandlesWatchedRootFileAndDirectoryTypeChanges() async throws {
    let dir = try temporaryDirectory()
    let fm = FileManager.default
    defer { try? fm.removeItem(atPath: dir) }
    let source = URL(fileURLWithPath: dir + "/source")
    let target = URL(fileURLWithPath: dir + "/target")
    try Data("single".utf8).write(to: source)
    try await applyWatchBatch(source: source.path, target: target.path, changed: [""])
    #expect(try Data(contentsOf: target) == Data("single".utf8))
    try fm.removeItem(at: source)
    try privateDirectory(source.path + "/empty")
    // A retry can encounter the directory already created by the previous attempt.
    for _ in 0..<2 {
        try await applyWatchBatch(source: source.path, target: target.path, changed: ["empty", ""], removed: [""])
    }
    #expect(try fm.contentsOfDirectory(atPath: target.path) == ["empty"])
    try fm.removeItem(at: source)
    try Data("file again".utf8).write(to: source)
    try await applyWatchBatch(
        source: source.path, target: target.path, changed: [""], removedDirectories: ["", "empty"])
    #expect(try Data(contentsOf: target) == Data("file again".utf8))
    try fm.removeItem(at: source)
    try await applyWatchBatch(source: source.path, target: target.path, removed: [""])
    #expect(!fm.fileExists(atPath: target.path))
}

@Test func composeWatchSyncMatchesWatchRootBasenameOnlyForFiles() async throws {
    let dir = try temporaryDirectory()
    let fm = FileManager.default
    defer { try? fm.removeItem(atPath: dir) }
    let source = URL(fileURLWithPath: dir + "/project.js")
    let target = URL(fileURLWithPath: dir + "/guest")
    let rule: JSON = [
        "action": "sync", "path": .string(source.path), "target": .string(target.path), "include": ["*.js"],
    ]
    let rules = try ComposeWatchRule.rules(service: ["develop": ["watch": .array([rule])]], loadWatchIgnores: false)
    let matches = try #require(rules.first).matches(relativePath:isDirectory:)
    try Data("selected".utf8).write(to: source)
    try await applyWatchBatch(source: source.path, target: target.path, changed: [""], matches: matches)
    #expect(try Data(contentsOf: target) == Data("selected".utf8))
    try fm.removeItem(at: source)
    try await applyWatchBatch(source: source.path, target: target.path, removed: [""], matches: matches)
    #expect(!fm.fileExists(atPath: target.path))

    // A directory named project.js is a base for relative patterns, even after it disappears.
    try privateDirectory(source.path)
    try await applyWatchBatch(source: source.path, target: target.path, changed: [""], matches: matches)
    #expect(!fm.fileExists(atPath: target.path))
    try privateDirectory(target.path)
    try fm.removeItem(at: source)
    try await applyWatchBatch(source: source.path, target: target.path, removedDirectories: [""], matches: matches)
    #expect(fm.fileExists(atPath: target.path))
}

@Test func composeWatchSyncRejectsUnsafePathsAndSymlinks() async throws {
    let dir = try temporaryDirectory()
    let fm = FileManager.default
    defer { try? fm.removeItem(atPath: dir) }
    let source = dir + "/source"
    let target = dir + "/target"
    let outside = dir + "/outside"
    try privateDirectory(source + "/sub")
    try privateDirectory(target)
    try privateDirectory(outside)
    let secret = URL(fileURLWithPath: outside + "/file")
    try Data("unchanged".utf8).write(to: secret)
    try Data("changed".utf8).write(to: URL(fileURLWithPath: source + "/sub/file"))
    try fm.createSymbolicLink(atPath: source + "/link", withDestinationPath: outside)
    try fm.createSymbolicLink(atPath: source + "/sub/filelink", withDestinationPath: secret.path)
    try fm.createSymbolicLink(atPath: target + "/sub", withDestinationPath: outside)
    for name in ["../escape", "/absolute", "a//b", "nul\0path", "link/file", "sub/filelink", "sub/file"] {
        await #expect(throws: (any Error).self) {
            try await applyWatchBatch(source: source, target: target, changed: [name])
        }
    }
    await #expect(throws: (any Error).self) {
        try await applyWatchBatch(source: source, target: target, removed: ["sub/file"])
    }
    await #expect(throws: (any Error).self) {
        try await applyWatchBatch(source: source + "/sub/file", target: "/", changed: [""])
    }
    #expect(try Data(contentsOf: secret) == Data("unchanged".utf8))
}

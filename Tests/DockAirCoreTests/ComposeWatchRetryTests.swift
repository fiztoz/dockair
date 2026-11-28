import Foundation
import Testing

@testable import DockAirCore

private func retryService(_ rules: [JSON]) throws -> ComposeWatchedService {
    let config: JSON = [
        "name": "retry",
        "services": ["app": ["image": "busybox", "network_mode": "none", "develop": ["watch": .array(rules)]]],
    ]
    let project = try ComposeProject(config: config.data())
    return try ComposeWatchedService(project.services[0])
}

private func requireHostEdit(_ state: inout ComposeWatchedService) throws {
    let changed = try state.scan()
    try #require(changed)
}

// Use the same file payload, shell executor and per-entry operations as a stock guest.
// These regressions use only directories under the test's private temporary root.
private func deliverToLocalDirectory(_ rule: ComposeWatchRule, _: String, _ changes: ComposeWatchDelta) async throws {
    let target = try #require(rule.target)
    guard
        let batch = try await ComposeWatchSyncBatch.prepare(
            source: rule.path, target: target, changed: changes.changed, removedFiles: changes.removedFiles,
            removedDirectories: changes.removedDirectories, matches: { rule.matches(relativePath: $0, isDirectory: $1) }
        )
    else { return }
    let input = try FileHandle(forReadingFrom: URL(fileURLWithPath: batch.archive))
    defer {
        try? input.close()
        withExtendedLifetime(batch) {}
    }
    _ = try await ProcessRunner(binary: "/bin/sh", environment: ["PATH": "/usr/bin:/bin"])
        .checked(["-c", composeWatchGuestScript], stdin: input)
}

@Test func composeWatchRetryDeletesAFileWhoseSyncSucceededBeforeALintHookFailed() async throws {
    let dir = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let source = dir + "/lint.txt"
    let dest = dir + "/installed.txt"
    let hook = ["sh", "-c", "test ! -f \"$1\"", "lint", dest]
    var state = try retryService([
        [
            "action": "sync+exec", "path": .string(source), "target": .string(dest),
            "exec": ["command": .strings(hook)],
        ]
    ])
    var hooks = 0
    func runHook(_ args: [String]) async throws {
        #expect(args == ["exec", "first"] + hook)
        hooks += 1
        _ = try await ProcessRunner(binary: "/bin/sh").checked(Array(hook.dropFirst()))
    }
    try Data("invalid source".utf8).write(to: URL(fileURLWithPath: source))
    try requireHostEdit(&state)
    await #expect(throws: CommandError.self) {
        try await state.deliver(to: ["first"], transfer: deliverToLocalDirectory, docker: runHook)
    }
    #expect(try String(contentsOfFile: dest, encoding: .utf8) == "invalid source")
    try FileManager.default.removeItem(atPath: source)
    try requireHostEdit(&state)
    try await state.deliver(to: ["first"], transfer: deliverToLocalDirectory, docker: runHook)
    #expect(!FileManager.default.fileExists(atPath: dest))
    #expect(hooks == 2)
}

@Test func composeWatchRetryReconcilesOnlyAttemptedPathsAfterPartialGuestWrites() async throws {
    let dir = try temporaryDirectory()
    let fm = FileManager.default
    defer { try? fm.removeItem(atPath: dir) }
    let source = dir + "/host"
    let dest = dir + "/guest"
    try privateDirectory(source)
    try privateDirectory(dest + "/z")
    let existing = Data("guest only".utf8)
    try existing.write(to: URL(fileURLWithPath: dest + "/z/untracked"))
    var state = try retryService([["action": "sync", "path": .string(source), "target": .string(dest)]])
    for name in ["a", "z"] { try Data(name.utf8).write(to: URL(fileURLWithPath: source + "/" + name)) }
    try requireHostEdit(&state)
    await #expect(throws: CommandError.self) {
        try await state.deliver(to: ["first"], transfer: deliverToLocalDirectory) { _ in Issue.record("unexpected hook")
        }
    }
    #expect(try String(contentsOfFile: dest + "/a", encoding: .utf8) == "a")
    var replacement = state
    try Data("new edit".utf8).write(to: URL(fileURLWithPath: source + "/b"))
    try requireHostEdit(&replacement)
    var replacementPaths: [String] = []
    try await replacement.deliver(to: ["replacement"]) { _, _, changes in
        replacementPaths += changes.changed + changes.removedFiles + changes.removedDirectories
    } docker: { _ in
        Issue.record("unexpected hook")
    }
    #expect(replacementPaths == ["b"])
    // 'a' reached the guest before 'z' failed. It no longer exists on the host at retry.
    try fm.removeItem(atPath: source + "/a")
    try fm.moveItem(atPath: dest + "/z", toPath: dest + "/preserved")
    try requireHostEdit(&state)
    try await state.deliver(to: ["first"], transfer: deliverToLocalDirectory) { _ in Issue.record("unexpected hook") }
    #expect(!fm.fileExists(atPath: dest + "/a"))
    #expect(try String(contentsOfFile: dest + "/z", encoding: .utf8) == "z")
    #expect(try Data(contentsOf: URL(fileURLWithPath: dest + "/preserved/untracked")) == existing)
}

@Test func composeWatchRetryCoalescesRestartsAndDropsOldHooksOnReplacement() async throws {
    let dir = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let host = dir + "/host"
    try privateDirectory(host)
    var state = try retryService([
        ["action": "restart", "path": .string(host + "/one")],
        ["action": "restart", "path": .string(host + "/two")],
        ["action": "sync", "path": .string(host + "/edit"), "target": .string(dir + "/copy")],
    ])
    var calls: [[String]] = []
    func failRestart(_ args: [String]) async throws {
        calls.append(args)
        throw APIError(503, "restart unavailable")
    }
    for name in ["one", "two"] { try Data(name.utf8).write(to: URL(fileURLWithPath: host + "/" + name)) }
    try requireHostEdit(&state)
    await #expect(throws: APIError.self) {
        try await state.deliver(to: ["first"], transfer: deliverToLocalDirectory, docker: failRestart)
    }
    try Data("next edit".utf8).write(to: URL(fileURLWithPath: host + "/edit"))
    try requireHostEdit(&state)
    await #expect(throws: APIError.self) {
        try await state.deliver(to: ["first"], transfer: deliverToLocalDirectory, docker: failRestart)
    }
    #expect(calls == [["restart", "first"], ["restart", "first"]])
    try Data("new instance".utf8).write(to: URL(fileURLWithPath: host + "/edit"))
    try requireHostEdit(&state)
    try await state.deliver(to: ["replacement"], transfer: deliverToLocalDirectory) { _ in
        Issue.record("replayed hook on replacement")
    }
    #expect(try String(contentsOfFile: dir + "/copy", encoding: .utf8) == "new instance")
}

import Foundation
import Testing

@testable import DockAirCore

extension ComposeWatchedService {
    /// Drive one service through the same transfer, restart and exec phases as the event loop.
    mutating func deliver(
        to ids: [String], transfer: (ComposeWatchRule, String, ComposeWatchDelta) async throws -> Void,
        docker: ([String]) async throws -> Void
    ) async throws {
        try await synchronize(to: ids, transfer: transfer)
        var services = [self]
        var batch = ComposeWatchRestarts()
        defer { self = services[0] }
        try await batch.apply(to: &services) { roots, _, record in
            for id in ids where roots.values.contains(where: { $0.contains(id) }) {
                try await docker(["restart", id])
                record(id)
            }
        }
        try await services[0].executeHooks(docker: docker)
    }
}

private func replicaWatch(_ rules: [JSON], name: String = "app", buildContext: String? = nil) throws
    -> ComposeWatchedService
{
    var service: JSON = ["image": "alpine:3.22", "network_mode": "none", "develop": ["watch": .array(rules)]]
    if let buildContext { service["build"] = ["context": .string(buildContext)] }
    let project: JSON = ["name": "fanout", "services": .object([name: service])]
    return try ComposeWatchedService(ComposeProject(config: project.data()).services[0])
}

@Test func composeWatchReplicasJoiningWithoutEditsReceiveOnlyInitialSync() async throws {
    let dir = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let source = URL(fileURLWithPath: dir + "/content")
    try Data("seed".utf8).write(to: source)
    var state = try replicaWatch([
        ["action": "sync+restart", "path": .string(source.path), "target": "/seed.txt", "initial_sync": true],
        ["action": "sync", "path": .string(source.path), "target": "/later.txt"],
    ])
    var writes: [String] = []
    var restarted: [String] = []
    func copy(_ rule: ComposeWatchRule, _ id: String, _ delta: ComposeWatchDelta) async throws {
        #expect(delta.changed == [""] && delta.removedFiles.isEmpty && delta.removedDirectories.isEmpty)
        writes.append(id + (rule.target ?? ""))
    }
    try await state.reconcileMembership([], transfer: copy)
    try await state.initialSync(to: "one", transfer: copy)
    // The edit happens while up is waiting to start replica two.
    try Data("new startup input".utf8).write(to: source)
    try await state.initialSync(to: "two", transfer: copy)
    #expect(try state.scan())
    try await state.deliver(to: ["one", "two"], transfer: copy) { restarted.append($0.joined(separator: " ")) }
    #expect(writes == ["one/seed.txt", "two/seed.txt", "one/seed.txt", "one/later.txt", "two/later.txt"])
    #expect(restarted == ["restart one"])
    writes.removeAll()
    try await state.reconcileMembership(["one", "replacement", "third"], transfer: copy)
    try await state.reconcileMembership(["one", "replacement", "third"], transfer: copy)
    try await state.reconcileMembership([], transfer: copy)
    try await state.reconcileMembership(["resumed"], transfer: copy)
    #expect(writes == ["replacement/seed.txt", "third/seed.txt", "resumed/seed.txt"])
}

@Test func composeWatchReplicasRetryHooksIndependently() async throws {
    let dir = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let file = dir + "/edit"
    var state = try replicaWatch([
        ["action": "sync+exec", "path": .string(file), "target": "/copy", "exec": ["command": ["check"]]],
        ["action": "sync+restart", "path": .string(file), "target": "/another"],
        ["action": "restart", "path": .string(file)],
    ])
    let ids = ["one", "two", "three"]
    var writes: [String] = []
    var hooks: [[String]] = []
    var fail = true
    func copy(_ rule: ComposeWatchRule, _ id: String, _: ComposeWatchDelta) async throws {
        writes.append(id + (rule.target ?? ""))
    }
    func run(_ args: [String]) async throws {
        hooks.append(args)
        if fail && args == ["exec", "one", "check"] { throw APIError(503, "failed command on one replica") }
    }
    try await state.reconcileMembership(ids, transfer: copy)
    try Data("update".utf8).write(to: URL(fileURLWithPath: file))
    #expect(try state.scan())
    await #expect(throws: APIError.self) { try await state.deliver(to: ids, transfer: copy, docker: run) }
    #expect(writes == ids.flatMap { [$0 + "/copy", $0 + "/another"] })
    #expect(hooks == ids.map { ["restart", $0] } + ids.sorted().map { ["exec", $0, "check"] })
    writes.removeAll()
    hooks.removeAll()
    fail = false
    try await state.deliver(to: ids, transfer: copy, docker: run)
    #expect(writes.isEmpty)
    #expect(hooks == [["exec", "one", "check"]])
}

@Test func composeWatchReplicasBuildOnceAndRetryOnlyFailedBuilds() async throws {
    let dir = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let paths = [dir + "/Dockerfile", dir + "/lock"]
    var state = try replicaWatch(paths.map { ["action": "rebuild", "path": .string($0)] }, buildContext: dir)
    for path in paths { try Data("changed".utf8).write(to: URL(fileURLWithPath: path)) }
    #expect(try state.scan())
    #expect(state.needsRebuild)
    // A failed build leaves the previous inputs in place on the next scan.
    #expect(try !state.scan())
    #expect(state.needsRebuild)
    state.didRebuild()
    try await state.deliver(to: ["one", "two"]) { _, _, _ in
        Issue.record("unexpected sync")
    } docker: { _ in
        Issue.record("unexpected hook")
    }
    #expect(!state.needsRebuild)
}

@Test func composeWatchRestartsCoalesceRootsAndPreserveNewEditsAcrossPartialFailure() async throws {
    let dir = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = dir + "/trigger"
    let rules: [JSON] = [["action": "sync+restart", "path": .string(path), "target": "/config"]]
    var states = try ["api", "db"].map { try replicaWatch(rules, name: $0) }
    let groups = [["api1", "api2"], ["db1"]]
    func scan(_ states: inout [ComposeWatchedService]) async throws {
        for i in states.indices {
            #expect(try states[i].scan())
            try await states[i].synchronize(to: groups[i]) { _, _, _ in }
        }
    }
    try Data("first".utf8).write(to: URL(fileURLWithPath: path))
    try await scan(&states)
    var restarts = ComposeWatchRestarts()
    let expected: [String: Set<String>] = ["api": ["api1", "api2"], "db": ["db1"]]
    await #expect(throws: APIError.self) {
        try await restarts.apply(to: &states) { roots, completed, record in
            #expect(roots == expected && completed.isEmpty)
            record("api1")
            throw APIError(503, "second restart failed")
        }
    }
    try Data("a later write".utf8).write(to: URL(fileURLWithPath: path))
    for i in states.indices { #expect(try states[i].scan()) }
    await #expect(throws: APIError.self) {
        try await states[0].synchronize(to: groups[0]) { _, id, _ in
            if id == "api2" { throw APIError(503, "partial configuration transfer") }
        }
    }
    try await states[1].synchronize(to: groups[1]) { _, _, _ in }
    try await restarts.apply(to: &states) { _, _, _ in Issue.record("restarted with an incomplete transfer") }
    try await states[0].synchronize(to: groups[0]) { _, _, _ in }
    var acknowledgements: [Set<String>] = []
    try await restarts.apply(to: &states) { roots, completed, record in
        #expect(roots == expected)
        acknowledgements.append(completed)
        for id in roots.values.flatMap({ $0 }) where !completed.contains(id) { record(id) }
    }
    #expect(acknowledgements == [["api1"], []])
    #expect(states.allSatisfy { $0.restartTickets.isEmpty })
}

@Test func composeWatchReplicasEventSubscriptionReconcilesAfterReconnect() async throws {
    let dir = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let socket = dir + "/watch.sock"
    let store = try Store(directory: dir + "/state")
    let gateway = Gateway(store: store, runtime: FixtureRuntime())
    var server = try await GatewayServer.start(gateway: gateway, socket: socket)
    let path = try composeWatchMembershipPath(project: "fanout")
    let changes = ComposeWatchChanges()
    let observer = Task { await observeComposeWatchMembership(socket: socket, path: path, changes: changes) }
    do {
        try await eventually { changes.take() == [.membership] }
        await gateway.emit("container", "start", "joined", labels: ["com.dockair.compose.project": "fanout"])
        try await eventually { changes.take() == [.membership] }
        await server.stop()
        server = try await GatewayServer.start(
            gateway: Gateway(store: store, runtime: FixtureRuntime()), socket: socket)
        try await eventually { changes.take() == [.membership] }
    } catch {
        observer.cancel()
        await observer.value
        await server.stop()
        throw error
    }
    observer.cancel()
    await observer.value
    await server.stop()
}

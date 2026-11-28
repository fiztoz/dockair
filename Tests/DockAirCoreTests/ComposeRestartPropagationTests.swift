import Testing

@testable import DockAirCore

private func propagationProject(
    socket: String, revision: String = "one", scale: Int = 2, upstreamRevision: String = "one"
) throws -> ComposeOrchestrator {
    let stock: JSON = ["image": "alpine", "network_mode": "none"]
    let restart: JSON = ["condition": "service_started", "restart": true]
    var services: JSON = [:]
    for name in ["base", "db", "cache", "app", "chain", "other"] { services[name] = stock }
    services["base"]["environment"] = ["REVISION": .string(upstreamRevision)]
    for provider in ["db", "cache"] { services[provider]["environment"] = ["REVISION": .string(revision)] }
    services["db"]["scale"] = .integer(Int64(scale))
    services["db"]["depends_on"] = ["base": ["condition": "service_started"]]
    services["app"]["scale"] = 2
    services["app"]["depends_on"] = ["db": restart, "cache": restart]
    services["chain"]["depends_on"] = ["app": restart]
    services["other"]["depends_on"] = ["db": ["condition": "service_started", "restart": false]]
    let model: JSON = ["name": "propagate", "services": services]
    return try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
}

private func consumerBoots(_ store: Store, _ runtime: FixtureRuntime) async throws -> [String: String] {
    var result: [String: String] = [:]
    for service in ["app-1", "app-2", "chain-1", "other-1"] {
        let record = try store.container("propagate-" + service)
        // Tie a start to the immutable ID; replacing a consumer would also change this value.
        let status = try await runtime.container(record.runtimeName)["status"]
        result[service] = record.id + "/" + status["startedDate"].string
    }
    return result
}

@Test func composeRestartPropagationDeduplicatesAcrossProvidersAndReplicas() async throws {
    try await withComposeRecreationFixture { _, store, runtime, _, socket in
        let initial = try propagationProject(socket: socket)
        let up = ComposeOperation.up(wait: true)
        try await initial.run(up)
        let before = try await consumerBoots(store, runtime)
        let apps = try ["app-1", "app-2"].map { try store.container("propagate-" + $0).id }
        let scaled = try propagationProject(socket: socket, scale: 3)
        try await scaled.run(up)
        try await initial.run(up)
        #expect(try await consumerBoots(store, runtime) == before)

        let changed = try propagationProject(socket: socket, revision: "two")
        let count = await runtime.startCount
        try await changed.run(up)
        #expect(await runtime.startCount == count + 5)  // two db, one cache, two existing app replicas
        let after = try await consumerBoots(store, runtime)
        #expect(after["app-1"] != before["app-1"] && after["app-2"] != before["app-2"])
        #expect(after["chain-1"] == before["chain-1"] && after["other-1"] == before["other-1"])
        #expect(try ["app-1", "app-2"].map { try store.container("propagate-" + $0).id } == apps)
        try await changed.run(up)
        #expect(try await consumerBoots(store, runtime) == after)
        #expect(await runtime.startCount == count + 5)
        try await changed.run(.down)
        #expect(store.snapshot().containers.isEmpty)
    }
}

@Test func composeRestartPropagationKeepsConsumersThroughStagingFailureAndResumesAfterProviderFailure() async throws {
    try await withComposeRecreationFixture { _, store, runtime, _, socket in
        let initial = try propagationProject(socket: socket)
        try await initial.run(.up(wait: true))
        let before = try await consumerBoots(store, runtime)
        let app = try store.container("propagate-app-1")
        let changed = try propagationProject(socket: socket, revision: "next")
        await runtime.setCreateFailure(true)
        try await expectComposeFailure(502, containing: "fixture create failure") {
            try await changed.run(.up(wait: false))
        }
        #expect(try await consumerBoots(store, runtime) == before)
        #expect(try await containerState(runtime.container(app.runtimeName)) == "running")
        await runtime.setCreateFailure(false)
        await runtime.setStartFailure(true)
        try await expectComposeFailure(502, containing: "fixture start failure") {
            try await changed.run(.up(wait: false))
        }
        #expect(try await containerState(runtime.container(app.runtimeName)) == "exited")
        await runtime.setStartFailure(false)
        try await changed.run(.up(wait: true))
        #expect(try store.container("propagate-app-1").id == app.id)
        #expect(try await containerState(runtime.container(app.runtimeName)) == "running")
        let after = try await consumerBoots(store, runtime)
        #expect(after["app-1"] != before["app-1"] && after["other-1"] == before["other-1"])
        try await changed.run(.down)
    }
}

@Test func composeRestartPropagationWatchForcesOnlyChangedServicesAndHonorsSelectedScope() async throws {
    try await withComposeRecreationFixture { _, store, runtime, _, socket in
        let initial = try propagationProject(socket: socket)
        let up = ComposeOperation.up(wait: false)
        try await initial.run(up)
        let base = try store.container("propagate-base-1").id
        let db = try store.container("propagate-db-1").id
        let cache = try store.container("propagate-cache-1").id
        let before = try await consumerBoots(store, runtime)
        // Base has drifted, but it is an upstream prerequisite of the watched db, outside the rebuild.
        let changed = try propagationProject(socket: socket, upstreamRevision: "drift")
        try await changed.run(up, selecting: ["db"], rebuilding: ["db"], watchScope: ["db", "base"])
        let first = try store.container("propagate-db-1").id
        #expect(first != db)
        #expect(try store.container("propagate-base-1").id == base)
        #expect(try await consumerBoots(store, runtime) == before)
        let count = await runtime.startCount
        try await changed.run(up, selecting: ["db"], rebuilding: ["db"])
        #expect(try store.container("propagate-db-1").id != first)
        #expect(try store.container("propagate-base-1").id == base)
        #expect(try store.container("propagate-cache-1").id == cache)
        let after = try await consumerBoots(store, runtime)
        #expect(after["app-1"] != before["app-1"] && after["app-2"] != before["app-2"])
        #expect(after["chain-1"] == before["chain-1"] && after["other-1"] == before["other-1"])
        #expect(await runtime.startCount == count + 4)
        try await changed.run(.down)
    }
}

import Foundation
import Testing

@testable import DockAirCore

private func restartModel(_ name: String = "restart", rules: [String: JSON], scale: [String: Int] = [:]) -> JSON {
    var services: [String: JSON] = [:]
    for (service, dependencies) in rules {
        services[service] = [
            "image": "alpine", "network_mode": "none", "pull_policy": "never",
            "scale": .integer(Int64(scale[service, default: 1])), "depends_on": dependencies,
        ]
    }
    return ["name": .string(name), "services": .object(services)]
}

private let restartEdge: JSON = ["condition": "service_started", "restart": true]

@Test func composeRestartFollowsOnlyOptedInDependentsAndRestartsStoppedReplicasInPlace() async throws {
    try await withReplicaFixture { store, runtime, _, socket in
        let model = restartModel(
            rules: [
                "db": [:], "api": ["db": restartEdge], "front": ["api": restartEdge],
                "unrelated": ["db": ["condition": "service_started"]], "isolated": [:],
            ], scale: ["api": 2])
        let engine = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        try await engine.run(.restart(services: ["db"]))  // No existing containers.
        #expect(await runtime.startCount == 0)
        try await engine.run(.up(wait: true))
        let ids = Set(store.snapshot().containers.keys)
        let root = try store.container("restart-db-1")
        let api1 = try store.container("restart-api-1")
        let api2 = try store.container("restart-api-2")
        let front = try store.container("restart-front-1")
        try await engine.run(.stop(services: ["api"]))
        let initial = await runtime.startCount
        let previousStops = await runtime.stopCalls.count
        try await engine.run(.restart(services: ["db", "db"]))
        #expect(await runtime.startCount == initial + 4)
        #expect(try await engine.runningContainerID(for: "api", index: 1) == api1.id)
        #expect(try await engine.runningContainerID(for: "api", index: 2) == api2.id)
        let stops = await runtime.stopCalls.dropFirst(previousStops).map(\.name)
        #expect(stops.first == root.runtimeName && stops.last == front.runtimeName)
        #expect(Set(store.snapshot().containers.keys) == ids)
        let after = await runtime.stopCalls.count
        try await engine.run(.restart(services: ["api"], noDeps: true))
        #expect(await runtime.stopCalls.dropFirst(after).map(\.name) == [api1.runtimeName, api2.runtimeName])
        let leaf = await runtime.stopCalls.count
        try await engine.run(.restart(services: ["front"]))
        #expect(await runtime.stopCalls.dropFirst(leaf).map(\.name) == [front.runtimeName])
        await #expect(throws: APIError.self) { try await engine.run(.restart(services: ["missing", "db"])) }
        #expect(await runtime.startCount == initial + 7)
        let all = await runtime.startCount
        try await engine.run(.restart(noDeps: true))
        #expect(await runtime.startCount == all + ids.count)
        #expect(Set(store.snapshot().containers.keys) == ids)
    }
}

@Test func composeRestartChecksRetainedConditionsAndPreflightsPendingReplacements() async throws {
    try await withReplicaFixture { store, runtime, gateway, socket in
        var model = restartModel(rules: ["db": [:], "api": ["db": restartEdge]])
        let original = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        try await original.run(.up(wait: true))
        let db = try store.container("restart-db-1")
        let api = try store.container("restart-api-1")
        model["services"]["api"]["depends_on"]["db"]["condition"] = "service_healthy"
        let required = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        let before = await runtime.stopCalls.count
        do {
            try await required.run(.restart(services: ["db"]))
            Issue.record("restarted a dependent whose required source has no healthcheck")
        } catch let error as APIError {
            #expect(error.message.contains("no healthcheck"))
        }
        #expect(await runtime.stopCalls.dropFirst(before).map(\.name) == [db.runtimeName])
        try await required.run(.restart(services: ["api"]))  // No waiting on unselected upstreams.
        model["services"]["api"]["depends_on"]["db"]["required"] = false
        let optional = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        let retry = await runtime.stopCalls.count
        try await optional.run(.restart(services: ["db"]))
        #expect(await runtime.stopCalls.dropFirst(retry).map(\.name) == [db.runtimeName, api.runtimeName])
        let moved = await gateway.handle(
            try Request(method: "POST", uri: "/containers/\(api.id)/rename?name=restart-api-1-next"))
        try #require(moved.status == 204)
        let preflight = await runtime.startCount
        await #expect(throws: APIError.self) { try await original.run(.restart(services: ["db"])) }
        #expect(await runtime.startCount == preflight)
    }
}

@Test func composeRestartWatchPinsEditedReplicasAndAcknowledgesSuccessfulWork() async throws {
    try await withReplicaFixture { store, runtime, _, socket in
        let model = restartModel(
            rules: ["db": [:], "api": ["db": restartEdge], "front": ["api": restartEdge]],
            scale: ["db": 2, "api": 2])
        let engine = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        try await engine.run(.up(wait: true))
        let db = try store.container("restart-db-2").id
        let api1 = try store.container("restart-api-1").id
        let api2 = try store.container("restart-api-2").id
        let front = try store.container("restart-front-1").id
        var acknowledged: [String] = []
        try await engine.restartWatchServices(rootIDs: ["db": [db]], scope: ["db", "api"], completedIDs: [api1]) {
            acknowledged.append($0)
        }
        #expect(acknowledged == [db, api2])
        let before = await runtime.startCount
        try await engine.restartWatchServices(
            rootIDs: ["db": [db]], completedIDs: Set(acknowledged + [api1])
        ) { acknowledged.append($0) }
        #expect(acknowledged == [db, api2, front])
        #expect(await runtime.startCount == before + 1)
        acknowledged.removeAll()
        try await engine.restartWatchServices(rootIDs: ["db": ["obsolete"]], completedIDs: []) {
            acknowledged.append($0)
        }
        #expect(acknowledged.isEmpty)
        try await engine.restartWatchServices(rootIDs: ["db": [db], "api": ["obsolete"]], completedIDs: []) {
            acknowledged.append($0)
        }
        #expect(acknowledged == [db])
    }
}

@Test func composeRestartAcceptsFirstCompletedReplicaWhileAnotherJobIsRunning() async throws {
    try await withReplicaFixture { store, runtime, _, socket in
        var model = restartModel(rules: ["job": [:], "consumer": ["job": restartEdge]], scale: ["job": 2])
        let original = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        try await original.run(.up(wait: true))
        let job1 = try store.container("restart-job-1")
        let job2 = try store.container("restart-job-2")
        let consumer = try store.container("restart-consumer-1")
        model["services"]["consumer"]["depends_on"]["job"]["condition"] = "service_completed_successfully"
        let engine = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        let before = await runtime.startCount
        let restarting = Task { try await engine.run(.restart(services: ["job"])) }
        defer { restarting.cancel() }
        try await eventually { await runtime.startCount == before + 2 }
        // Simulate the runtime reporting that only the second migration replica exited.
        var native = try await runtime.container(job2.runtimeName)
        native["status"]["state"] = "stopped"
        await runtime.replaceSnapshot(job2.runtimeName, with: native)
        try store.update { $0.containers[job2.id]?.exitCode = 0 }
        try await eventually { await runtime.startCount == before + 3 }
        try await restarting.value
        #expect(try await engine.runningContainerID(for: "job") == job1.id)
        #expect(try await engine.runningContainerID(for: "consumer") == consumer.id)
    }
}

@Test func composeRestartWatchRetriesDependentAfterFailureWithoutReplayingTheRoot() async throws {
    try await withReplicaFixture { store, runtime, _, socket in
        var model = restartModel(rules: ["server": [:], "client": ["server": restartEdge]])
        let original = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        try await original.run(.up(wait: true))
        let server = try store.container("restart-server-1")
        let client = try store.container("restart-client-1")
        model["services"]["client"]["depends_on"]["server"]["condition"] = "service_healthy"
        let unhealthy = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        var acknowledged: [String] = []
        do {
            try await unhealthy.restartWatchServices(rootIDs: ["server": [server.id]], completedIDs: []) {
                acknowledged.append($0)
            }
            Issue.record("accepted a required health condition without a healthcheck")
        } catch let error as APIError {
            #expect(error.message.contains("no healthcheck"))
        }
        #expect(acknowledged == [server.id])
        // Fix the consumer's dependency declaration and retry this same Watch batch.
        try await original.restartWatchServices(rootIDs: ["server": [server.id]], completedIDs: Set(acknowledged)) {
            acknowledged.append($0)
        }
        #expect(acknowledged == [server.id, client.id])
        #expect(await runtime.stopCalls.map(\.name) == [server.runtimeName, client.runtimeName])
    }
}

@Test(.enabled(if: (try? executablePath("docker")) != nil && (try? executablePath("docker-compose")) != nil))
func composeRestartCLIResolvesTargetProfileDependentsAndReadsPipedConfigOnce() async throws {
    try await withReplicaFixture { store, runtime, _, socket in
        let directory = URL(fileURLWithPath: socket).deletingLastPathComponent()
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let file = directory.appendingPathComponent("compose.yaml")
        let yaml = Data(
            """
            services:
              db:
                image: alpine
                profiles: [tools]
                network_mode: none
                env_file: [removed-after-creation.env]
                depends_on: [unused]
              unused:
                image: alpine
                network_mode: none
                privileged: true
                env_file: [missing-unrelated.env]
              cold:
                image: alpine
                network_mode: none
              api:
                image: alpine
                profiles: [tools]
                network_mode: none
                depends_on:
                  db: {condition: service_started, restart: true}
              audit:
                image: alpine
                profiles: [audit]
                network_mode: none
                depends_on:
                  db: {condition: service_started, restart: true, required: false}
              ignored:
                image: alpine
                profiles: [other]
                network_mode: none
                depends_on:
                  db: {condition: service_started, restart: true, required: false}
            """.utf8)
        try yaml.write(to: file)
        try Data("COMPOSE_PROFILES=audit\n".utf8).write(to: directory.appendingPathComponent(".env"))
        let model = restartModel("restartprofiles", rules: ["db": [:], "api": [:], "audit": [:], "ignored": [:]])
        let initial = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        try await initial.run(.up(wait: true))
        let db = try store.container("restartprofiles-db-1").runtimeName
        let api = try store.container("restartprofiles-api-1").runtimeName
        let audit = try store.container("restartprofiles-audit-1").runtimeName
        let cli = ProcessRunner(
            binary: root.appendingPathComponent(".build/debug/dockair").path,
            environment: ProcessInfo.processInfo.environment.filter {
                !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("COMPOSE_")
            })
        let base = ["compose", "-p", "restartprofiles", "--project-directory", directory.path]
        let open = Pipe()
        let marker = Data("caller owns this stdin".utf8)
        try open.fileHandleForWriting.write(contentsOf: marker)
        _ = try await cli.checked(
            base + ["restart", "--socket", socket, "db"], timeout: .seconds(12), stdin: open.fileHandleForReading)
        try open.fileHandleForWriting.close()
        #expect(try open.fileHandleForReading.readToEnd() == marker)
        #expect(await runtime.stopCalls.map(\.name) == [db, api, audit])
        let piped = Pipe()
        try piped.fileHandleForWriting.write(contentsOf: yaml)
        try piped.fileHandleForWriting.close()
        _ = try await cli.checked(
            base + ["--socket", socket, "-f", "-", "restart", "db"], stdin: piped.fileHandleForReading)
        #expect(await runtime.stopCalls.map(\.name) == [db, api, audit, db, api, audit])
        _ = try await cli.checked(base + ["-f", file.path, "restart", "--socket", socket, "--no-deps", "db"])
        #expect(await runtime.stopCalls.map(\.name) == [db, api, audit, db, api, audit, db])
        let count = await runtime.startCount
        _ = try await cli.checked(base + ["-f", file.path, "restart", "--socket", socket, "--no-deps", "cold"])
        #expect(store.snapshot().containers.count == 4 && store.snapshot().networks.isEmpty)
        #expect(await runtime.startCount == count)
        await #expect(throws: (any Error).self) {
            _ = try await cli.checked(base + ["-f", file.path, "restart", "--socket", socket, "--no-deps", "typo"])
        }

        // Run the installed upstream command against this same in-process gateway. Mark
        // one real running fixture as visible to its standard Compose label filters.
        let ignored = try store.container("restartprofiles-ignored-1")
        let labels: [String: String] = [
            "project": "restartprofiles", "service": "ignored", "container-number": "1", "oneoff": "False",
            "config-hash": "restart-fixture",
        ]
        try store.update { snapshot in
            for (key, value) in labels {
                snapshot.containers[ignored.id]?.config["Labels"]["com.docker.compose." + key] = .string(value)
            }
        }
        let stock = ProcessRunner(
            binary: try executablePath("docker"), environment: ProcessInfo.processInfo.environment)
        let stockArgs = ["--host", "unix://" + socket, "compose", "-p", "restartprofiles", "-f", file.path]
        let listed = try await stock.checked(stockArgs + ["--profile", "other", "ps", "--all", "--quiet", "ignored"])
        #expect(String(decoding: listed, as: UTF8.self).contains(ignored.id))
        _ = try await stock.checked(stockArgs + ["restart", "--no-deps", "cold"])
        await #expect(throws: (any Error).self) {
            _ = try await stock.checked(stockArgs + ["restart", "--no-deps", "typo"])
        }
        #expect(await runtime.startCount == count)
        #expect(
            Set(store.snapshot().containers.values.map(\.name))
                == Set(["db", "api", "audit", "ignored"].map { "restartprofiles-" + $0 + "-1" }))
    }
}

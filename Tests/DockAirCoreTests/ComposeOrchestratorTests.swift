import ContainerizationEXT4
import Foundation
import Synchronization
import SystemPackage
import Testing

@testable import DockAirCore

func withComposeRecreationFixture(
    _ body: (String, Store, FixtureRuntime, Gateway, String) async throws -> Void
) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory + "/state")
    let runtime = FixtureRuntime()
    await runtime.holdProcess(ControlledProcess())
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    do {
        try await body(directory, store, runtime, gateway, server.socket)
    } catch {
        await server.stop()
        throw error
    }
    await server.stop()
}

private func migrationProject(socket: String) throws -> ComposeOrchestrator {
    let model: JSON = [
        "name": "migration",
        "services": [
            "migrate": ["image": "alpine", "network_mode": "none"],
            "app": [
                "image": "alpine", "network_mode": "none",
                "depends_on": ["migrate": ["condition": "service_completed_successfully", "required": true]],
            ],
        ],
    ]
    return try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
}

@Test func composeUpNoDepsStartsTheStockTargetWithoutRunningOrWaitingForItsMigration() async throws {
    try await withComposeRecreationFixture { _, store, runtime, _, socket in
        let engine = try migrationProject(socket: socket)
        try await engine.run(.up(wait: true, only: ["app"]))
        let app = try store.container("migration-app-1")
        #expect(Set(store.snapshot().containers.keys) == [app.id])
        #expect(await runtime.startCount == 1)
        try await engine.run(.up(wait: true, only: ["app"]))
        #expect(try store.container("migration-app-1").id == app.id)
        await #expect(throws: APIError.self) { try await engine.run(.up(wait: false, only: ["unknown", "migrate"])) }
        #expect(Set(store.snapshot().containers.keys) == [app.id])
    }
}

@Test func composeDownRemovingOrphansKeepsInactiveProfilesAndForeignContainers() async throws {
    try await withComposeRecreationFixture { _, store, _, gateway, socket in
        let service: JSON = ["image": "alpine", "networks": ["back": [:]]]
        var model: JSON = [
            "name": "cleanup", "networks": ["back": ["name": "cleanup_back"]],
            "services": ["api": service, "gone": service, "profiled": service],
        ]
        model["services"]["gone"]["container_name"] = "custom-orphan"
        let full = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        try await full.run(.up(wait: true))
        let gone = try store.container("custom-orphan").id
        let profiled = try store.container("cleanup-profiled-1").id
        let foreign: JSON = [
            "Image": "alpine", "HostConfig": ["NetworkMode": "none"],
            "Labels": ["com.docker.compose.project": "cleanup", "com.docker.compose.service": "upstream"],
        ]
        let reply = await gateway.handle(
            try Request(method: "POST", uri: "/containers/create?name=cleanup-upstream-1", body: foreign.data()))
        try #require(reply.status == 201)
        let foreignID = try JSON.decode(reply.body)["Id"].string
        model["services"] = ["api": service]
        var project = try ComposeProject(config: model.data())
        model["services"]["profiled"] = ["profiles": ["debug"], "untranslated-inactive-option": true]
        try project.includeDeclaredServiceNames(from: model.data())
        let reduced = ComposeOrchestrator(project: project, socket: socket)
        _ = try await reduced.request("/containers/" + gone + "/rename?name=manually-renamed", method: "POST")
        try await expectComposeFailure(409, containing: "ownership of orphan") {
            try await reduced.run(.downRemovingOrphans(volumes: true))
        }
        #expect(store.snapshot().containers.count == 4)
        _ = try await reduced.request("/containers/" + gone + "/rename?name=custom-orphan", method: "POST")
        try await reduced.run(.down)
        #expect(Set(store.snapshot().containers.keys) == [gone, profiled, foreignID])
        #expect(store.snapshot().networks.values.contains { $0["Name"] == "cleanup_back" })
        try await reduced.run(.downRemovingOrphans(volumes: true))
        #expect(Set(store.snapshot().containers.keys) == [profiled, foreignID])
        #expect(store.snapshot().networks.values.contains { $0["Name"] == "cleanup_back" })
    }
}

@Test func composeFileRotationRechecksTheConsumerBeforeReuseAndReplacement() async throws {
    try await withComposeRecreationFixture { directory, store, runtime, _, socket in
        let file = URL(fileURLWithPath: directory + "/settings")
        try Data("initial".utf8).write(to: file)
        let model: JSON = [
            "name": "rotation", "configs": ["settings": ["file": .string(file.path)]],
            "services": [
                "db": ["image": "alpine", "network_mode": "none"],
                "app": [
                    "image": "alpine", "network_mode": "none", "configs": [["source": "settings", "mode": "0444"]],
                    "depends_on": ["db": ["condition": "service_started"]],
                ],
            ],
        ]
        let project = try ComposeProject(config: model.data())
        let compose = ComposeOrchestrator(project: project, socket: socket)
        let up = ComposeOperation.up(wait: true)
        try await compose.run(up)
        let initial = try store.container("rotation-app-1")
        let database = try store.container("rotation-db-1")

        // Rotate after project preflight while the dependent is still waiting to be reconciled.
        try await compose.run(up, selecting: nil, rebuilding: []) { service, _ in
            if service.name == "db" { try Data("after-db".utf8).write(to: file, options: .atomic) }
        }
        let current = try store.container("rotation-app-1")
        try #require(current.id != initial.id)

        // A second rotation during staged creation must leave the current service running.
        try Data("before-stage".utf8).write(to: file, options: .atomic)
        await runtime.pauseCreate(failing: false)
        let update = Task { try await compose.run(up) }
        do {
            try await eventually { await runtime.createPending }
            try Data("during-stage".utf8).write(to: file, options: .atomic)
        } catch {
            await runtime.releaseCreate()
            _ = await update.result
            throw error
        }
        await runtime.releaseCreate()
        try await expectComposeFailure(409, containing: "file grants") { try await update.value }
        #expect(try store.container("rotation-app-1").id == current.id)
        #expect(try await containerState(runtime.container(current.runtimeName)) == "running")
        try await compose.run(up)
        let recovered = try store.container("rotation-app-1")
        #expect(recovered.id != current.id)
        try await compose.run(up)
        #expect(try store.container("rotation-app-1").id == recovered.id)
        #expect(Set(store.snapshot().containers.keys) == [recovered.id, database.id])
        try await compose.run(.down)
    }
}

@Test func composeExecPinsTheCurrentRunningContainerAndChecksServiceOwnership() async throws {
    try await withComposeRecreationFixture { _, store, _, _, socket in
        func compose(_ project: String, service: String, revision: String) throws -> ComposeOrchestrator {
            let model: JSON = [
                "name": .string(project),
                "services": .object([
                    service: [
                        "container_name": "exec-target", "network_mode": "none", "image": "alpine",
                        "environment": ["REVISION": .string(revision)],
                    ]
                ]),
            ]
            return try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        }
        let initial = try compose("exec-owner", service: "app", revision: "one")
        let edited = try compose("exec-owner", service: "app", revision: "two")
        let foreign = try compose("other", service: "app", revision: "one")
        let peer = try compose("exec-owner", service: "peer", revision: "one")
        try await expectComposeFailure(400, containing: "unknown Compose service") {
            _ = try await initial.runningContainerID(for: "unknown")
        }
        try await expectComposeFailure(409, containing: "not running") {
            _ = try await initial.runningContainerID(for: "app")
        }
        try await initial.run(.up(wait: true))
        let first = try store.container("exec-target").id
        #expect(try await edited.runningContainerID(for: "app") == first)
        try await expectComposeFailure(409, containing: "belongs to another project") {
            _ = try await foreign.runningContainerID(for: "app")
        }
        try await expectComposeFailure(409, containing: "belongs to another project") {
            _ = try await peer.runningContainerID(for: "peer")
        }
        try await edited.run(.up(wait: true))
        let next = try await edited.runningContainerID(for: "app")
        #expect(next != first)
        #expect(try store.container("exec-target").id == next)
        try await edited.run(.stop())
        try await expectComposeFailure(409, containing: "not running") {
            _ = try await edited.runningContainerID(for: "app")
        }
        try await edited.run(.down)
    }
}

@Test func composeContainerNameProtectsForeignAndPreviouslyNamedServices() async throws {
    try await withComposeRecreationFixture { _, store, runtime, _, socket in
        func orchestrator(_ project: String, named name: String?) throws -> ComposeOrchestrator {
            var model: JSON = [
                "name": .string(project),
                "services": ["web": ["image": "alpine", "network_mode": "none"]],
            ]
            if let name { model["services"]["web"]["container_name"] = .string(name) }
            return try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        }
        let generated = try orchestrator("owner", named: nil)
        let custom = try orchestrator("owner", named: "custom-api")
        try await generated.run(.up(wait: true))
        let legacy = try store.container("owner-web-1")
        #expect(legacy.config["Labels"]["com.dockair.compose.container-name"] == .null)
        try await expectComposeFailure(409, containing: "original configuration") {
            try await custom.run(.up(wait: true))
        }
        try await expectComposeFailure(409, containing: "original configuration") { try await custom.run(.down) }
        try await generated.run(.up(wait: true))
        #expect(Set(store.snapshot().containers.keys) == [legacy.id])
        try await generated.run(.down)

        try await custom.run(.up(wait: true))
        let owner = try store.container("custom-api")
        let change = try orchestrator("owner", named: "custom-api-next")
        let other = try orchestrator("other", named: "custom-api")
        for operation: ComposeOperation in [.up(wait: true), .start(wait: true), .stop(), .downWithVolumes] {
            try await expectComposeFailure(409, containing: "original configuration") {
                try await change.run(operation)
            }
            try await expectComposeFailure(409, containing: "belongs to another project") {
                try await other.run(operation)
            }
        }
        try await custom.run(.up(wait: true))
        let service = try #require(custom.project.services.first)
        #expect(try await custom.runningWatchContainer(service) == owner.id)
        #expect(Set(store.snapshot().containers.keys) == [owner.id])
        #expect(try await containerState(runtime.container(owner.runtimeName)) == "running")
        try await custom.run(.down)
        #expect(store.snapshot().containers.isEmpty)
    }
}

@Test func composeStopPreservesContainersAndStopsDependentsFirst() async throws {
    try await withComposeRecreationFixture { _, store, runtime, gateway, socket in
        let model: JSON = [
            "name": "halt",
            "services": [
                "db": ["image": "alpine", "network_mode": "none"],
                "app": [
                    "image": "alpine", "network_mode": "none",
                    "depends_on": ["db": ["condition": "service_started", "required": true]],
                ],
            ],
        ]
        let compose = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        try await compose.run(.stop())
        try await compose.run(.up(wait: true))
        let db = try store.container("halt-db-1")
        let app = try store.container("halt-app-1")
        try await expectComposeFailure(400, containing: "unknown Compose service") {
            try await compose.run(.stop(services: ["app", "unknown"]))
        }
        // A foreign name for the second service in stop order must prevent the first stop too.
        let foreign = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=halt-db-1-next",
                body: JSON.object(["Image": "alpine", "HostConfig": ["NetworkMode": "none"]]).data()))
        try #require(foreign.status == 201)
        try await expectComposeFailure(409, containing: "halt-db-1-next") { try await compose.run(.stop()) }
        #expect(await runtime.stopCalls.isEmpty)
        try await compose.run(.stop(services: ["app", "app"]))
        try await compose.run(.stop(services: ["app"]))
        #expect(await runtime.stopCalls.map(\.name) == [app.runtimeName])
        #expect(try await containerState(runtime.container(db.runtimeName)) == "running")
        let id = try JSON.decode(foreign.body)["Id"].string
        try #require(await gateway.handle(try Request(method: "DELETE", uri: "/containers/" + id)).status == 204)
        try await compose.run(.up(wait: true))
        try await compose.run(.stop())
        #expect(await runtime.stopCalls.map(\.name) == [app.runtimeName, app.runtimeName, db.runtimeName])
        #expect(Set(store.snapshot().containers.keys) == [app.id, db.id])
        try await compose.run(.down)
    }
}

@Test func composeStartPinsExistingContainersBeforeStartingSelectedDependencies() async throws {
    try await withComposeRecreationFixture { _, store, runtime, gateway, socket in
        let model: JSON = [
            "name": "resume",
            "services": [
                "db": ["image": "alpine", "network_mode": "none"],
                "app": [
                    "image": "alpine", "network_mode": "none",
                    "depends_on": ["db": ["condition": "service_started"]],
                ],
                "other": ["image": "alpine", "network_mode": "none"],
            ],
        ]
        let engine = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        let start = ComposeOperation.start(wait: true, services: ["app", "app"])
        try await engine.run(.up(wait: false), selecting: ["db", "other"], rebuilding: [])
        try await engine.run(.stop())
        let starts = await runtime.startCount
        try await expectComposeFailure(404, containing: "resume-app-1") { try await engine.run(start) }
        try await expectComposeFailure(400, containing: "unknown Compose service") {
            try await engine.run(.start(wait: false, services: ["db", "typo"]))
        }
        #expect(await runtime.startCount == starts)
        try await engine.run(.up(wait: true))
        try await engine.run(.stop())
        let app = try store.container("resume-app-1")
        let db = try store.container("resume-db-1")
        let other = try store.container("resume-other-1")
        // An owned stage left by an interrupted up must keep both the dependency and the old app stopped.
        let next = await gateway.handle(
            try Request(method: "POST", uri: "/containers/create?name=resume-app-1-next", body: app.config.data()))
        try #require(next.status == 201)
        try await expectComposeFailure(409, containing: "pending replacement") { try await engine.run(start) }
        #expect(try await containerState(runtime.container(db.runtimeName)) == "exited")
        let nextID = try JSON.decode(next.body)["Id"].string
        try #require(await gateway.handle(try Request(method: "DELETE", uri: "/containers/" + nextID)).status == 204)

        var changed = model
        changed["services"]["app"]["image"] = "unbuilt:latest"
        changed["services"]["app"]["pull_policy"] = "never"
        changed["services"]["app"]["command"] = ["false"]
        let edited = try ComposeOrchestrator(project: ComposeProject(config: changed.data()), socket: socket)
        let before = await runtime.startCount
        try await edited.run(start)
        try await edited.run(start)
        #expect(await runtime.startCount == before + 2)
        #expect(try await edited.runningContainerID(for: "app") == app.id)
        #expect(try await edited.runningContainerID(for: "db") == db.id)
        #expect(try await containerState(runtime.container(other.runtimeName)) == "exited")
        #expect(Set(store.snapshot().containers.keys) == [app.id, db.id, other.id])
        try await edited.run(.down)
    }
}

@Test func composeExternalResourcesAreRequiredAndNeverOwned() async throws {
    try await withComposeRecreationFixture { _, store, _, gateway, socket in
        let model: JSON = [
            "name": "consumer",
            "networks": ["lane": ["name": "provided-lane", "ipam": [:], "external": true]],
            "volumes": [
                "files": ["name": "provided-files", "external": true], "private": ["name": "consumer_private"],
            ],
            "services": [
                "app": [
                    "image": "alpine", "networks": ["lane": nil],
                    "volumes": [["type": "volume", "source": "files", "target": "/shared"]],
                ], "other": ["image": "alpine", "network_mode": "none"],
            ],
        ]
        let consumer = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        try await expectComposeFailure(404, containing: "external Compose network") {
            try await consumer.run(.up(wait: false))
        }
        try await consumer.run(.up(wait: false), selecting: ["other"], rebuilding: [])
        try #require(store.snapshot().containers.count == 1 && store.snapshot().volumes.isEmpty)
        try await consumer.run(.downWithVolumes)
        let net = await gateway.handle(
            try Request(
                method: "POST", uri: "/networks/create",
                body: JSON.object([
                    "Name": "provided-lane", "Labels": ["provider": "independent"],
                ]).data()))
        try #require(net.status == 201)
        let id = try JSON.decode(net.body)["Id"].string
        try await expectComposeFailure(404, containing: "external Compose volume") {
            try await consumer.run(.up(wait: false))
        }
        try #require(store.snapshot().volumes.isEmpty && store.snapshot().containers.isEmpty)
        let (volume, _) = try store.createVolume(
            name: "provided-files", labels: ["provider": "independent"], options: ["type": "directory"])
        let old = try store.externalVolumeInstance("provided-files")
        try await consumer.run(.up(wait: false))
        try #require(store.snapshot().volumes["provided-files"] == volume)
        try #require(
            try store.container("consumer-app-1").mounts.contains { $0.name == "provided-files" && !$0.anonymous })
        try await consumer.run(.downWithVolumes)
        try #require(store.snapshot().containers.isEmpty && store.snapshot().volumes == ["provided-files": volume])
        try #require(store.snapshot().networks[id]?["Labels"]["provider"] == "independent")
        try store.removeVolume("provided-files")
        _ = try store.createVolume(name: "provided-files", labels: ["provider": "replacement"])
        let query = "?dockair-volume-instance=provided-files:" + old
        let stale = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create" + query,
                body: JSON.object(["Image": "alpine"]).data()))
        try #require(stale.status == 409 && store.snapshot().containers.isEmpty)
        let deletion = await gateway.handle(try Request(method: "DELETE", uri: "/volumes/provided-files" + query))
        try #require(deletion.status == 400 && store.snapshot().volumes["provided-files"] != nil)
        let removed = await gateway.handle(try Request(method: "DELETE", uri: "/networks/" + id))
        try #require(removed.status == 204)
        let replacement = await gateway.handle(
            try Request(
                method: "POST", uri: "/networks/create",
                body: JSON.object(["Name": "provided-lane"]).data()))
        try #require(replacement.status == 201)
        let staleNetwork: JSON = [
            "Image": "alpine", "HostConfig": ["NetworkMode": "provided-lane"],
            "NetworkingConfig": ["EndpointsConfig": ["provided-lane": ["NetworkID": .string(id)]]],
        ]
        let wrongNetwork = await gateway.handle(
            try Request(method: "POST", uri: "/containers/create", body: staleNetwork.data()))
        try #require(wrongNetwork.status == 400 && store.snapshot().containers.isEmpty)
        try await consumer.run(.downWithVolumes)
        try #require(store.snapshot().networks.count == 1 && store.snapshot().networks[id] == nil)
    }
}

@Test func composeExternalVolumeTeardownChecksLegacyGatewayBeforeAnyRemoval() throws {
    let older: JSON = ["integration": "XPC", "runtime": "ready", "version": "0.21.0"]
    let unrelated: JSON = ["Mounts": [["Name": "private"]]]
    let attached: JSON = ["Mounts": [["Name": "provided"]]]
    #expect(throws: APIError.self) {
        try checkComposeExternalTeardown(status: older, external: ["provided"], containers: [unrelated, attached])
    }
    try checkComposeExternalTeardown(status: older, external: ["provided"], containers: [unrelated])
    try checkComposeExternalTeardown(
        status: ["composeExternalVolumeProtection": true], external: ["provided"], containers: [attached])
}

@Test(arguments: [true, false]) func composeExternalFormerAnonymousVolumeSurvivesTeardown(recreate: Bool) async throws {
    try await withComposeRecreationFixture { _, store, _, _, socket in
        var model: JSON = [
            "name": "keep",
            "services": [
                "app": [
                    "image": "alpine", "network_mode": "none", "volumes": [["type": "volume", "target": "/work"]],
                ]
            ],
        ]
        let first = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        try await first.run(.up(wait: false))
        let name = try #require(try store.container("keep-app-1").mounts.first { $0.destination == "/work" }?.name)
        model["volumes"] = ["saved": ["name": .string(name), "external": true]]
        model["services"]["app"]["volumes"] = [["type": "volume", "target": "/work", "source": "saved"]]
        let second = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        if recreate {
            try await second.run(.up(wait: false))
            try #require(try store.container("keep-app-1").mounts.contains { $0.name == name && !$0.anonymous })
        }
        try await second.run(.downWithVolumes)
        try #require(store.snapshot().containers.isEmpty && Set(store.snapshot().volumes.keys) == [name])
    }
}

@Test(arguments: [false, true]) func composeMigrationWaitsForRecordedExitAndRerunsTheSameContainer(
    startExisting: Bool
) async throws {
    try await withComposeRecreationFixture { _, store, runtime, _, socket in
        let compose = try migrationProject(socket: socket)
        let job = ControlledProcess()
        await runtime.holdProcess(job)
        let initial = Task { try await compose.run(.up(wait: true)) }
        defer { initial.cancel() }
        try await eventually { await job.waitCount > 0 }
        let migration = try store.container("migration-migrate-1")
        // The SDK can show a stopped VM before it supplies the process exit code.
        await runtime.stop(migration.runtimeName, seconds: 0, signal: nil)
        try await Task.sleep(for: .milliseconds(300))
        #expect(store.snapshot().containers.count == 1)
        let appProcess = ControlledProcess()
        await runtime.holdProcess(appProcess)
        await job.finish(0)
        try await initial.value
        let app = try store.container("migration-app-1")
        #expect(try store.container(migration.id).exitCode == 0)
        #expect(try await containerState(runtime.container(app.runtimeName)) == "running")

        let repeatJob = ControlledProcess()
        await runtime.holdProcess(repeatJob)
        let repeated = Task { try await compose.run(startExisting ? .start(wait: true) : .up(wait: true)) }
        defer { repeated.cancel() }
        try await eventually { await repeatJob.waitCount > 0 }
        #expect(try store.container("migration-migrate-1").id == migration.id)
        #expect(try store.container(migration.id).exitCode == nil)
        await runtime.stop(migration.runtimeName, seconds: 0, signal: nil)
        await repeatJob.finish(0)
        try await repeated.value
        #expect(try store.container("migration-app-1").id == app.id)
        #expect(await runtime.startCount == 3)
        try await compose.run(.down)
    }
}

@Test(arguments: [false, true]) func composeMigrationFailurePreventsAppStart(wait: Bool) async throws {
    try await withComposeRecreationFixture { _, store, runtime, _, socket in
        let compose = try migrationProject(socket: socket)
        let job = ControlledProcess()
        await runtime.holdProcess(job)
        let up = Task { try await compose.run(.up(wait: wait)) }
        defer { up.cancel() }
        try await eventually { await job.waitCount > 0 }
        await job.finish(17)
        do {
            try await up.value
            Issue.record("started dependent app after failed migration")
        } catch let error as APIError {
            #expect(error.status == 409 && error.message.contains("migrate") && error.message.contains("17"))
        }
        #expect(try store.container("migration-migrate-1").exitCode == 17)
        #expect(store.snapshot().containers.count == 1)
        #expect(await runtime.startCount == 1)
        try await compose.run(.down)
    }
}

@Test func composeMigrationCancellationReleasesProjectAndLeavesDependentsUnstarted() async throws {
    try await withComposeRecreationFixture { _, store, runtime, _, socket in
        let compose = try migrationProject(socket: socket)
        let job = ControlledProcess()
        await runtime.holdProcess(job)
        let up = Task { try await compose.run(.up(wait: false)) }
        defer { up.cancel() }
        try await eventually { await job.waitCount > 0 }
        up.cancel()
        await #expect(throws: CancellationError.self) { try await up.value }
        #expect(store.snapshot().containers.count == 1)
        #expect(await runtime.startCount == 1)
        try await compose.run(.down)
        #expect(store.snapshot().containers.isEmpty)
    }
}

@Test func composeWatchStartsSelectedServicesAndDependenciesWithOnlyTheirResources() async throws {
    try await withComposeRecreationFixture { _, store, _, _, socket in
        let config: JSON = [
            "name": "dev", "volumes": ["unused": ["name": "dev_unused"]],
            "networks": ["unused": ["name": "dev_unused"]],
            "services": [
                "database": ["image": "alpine", "network_mode": "none"],
                "app": [
                    "image": "alpine", "network_mode": "none",
                    "depends_on": ["database": ["condition": "service_started"]],
                ],
                "unrelated": [
                    "image": "alpine", "networks": ["unused": nil],
                    "volumes": [["type": "volume", "source": "unused", "target": "/unused"]],
                ],
            ],
        ]
        let compose = try ComposeOrchestrator(project: ComposeProject(config: config.data()), socket: socket)
        var starts: [String] = []
        try await compose.run(.up(wait: true), selecting: ["app"], rebuilding: []) { service, id in
            #expect(!id.isEmpty)
            starts.append(service.name)
        }
        #expect(starts == ["database", "app"])
        #expect(store.snapshot().containers.count == 2)
        #expect(store.snapshot().volumes.isEmpty && store.snapshot().networks.isEmpty)
        try await compose.run(.down)
    }
}

@Test func composeBuildSuppliesMissingOutputAliasesBeforePullingOrRejectingThem() async throws {
    try await withComposeRecreationFixture { _, _, runtime, _, socket in
        let primary = "z-primary"
        let alias = "docker.io/library/a-alias:latest"
        let recipe: JSON = ["context": "/source", "tags": ["a-alias"]]
        for policy in ["never", "missing"] {
            let services: JSON = [
                "app": ["image": .string(primary), "build": recipe, "network_mode": "none"],
                "sidecar": ["image": .string(alias), "pull_policy": .string(policy), "network_mode": "none"],
            ]
            let project = try ComposeProject(config: JSON.object(["name": "alias", "services": services]).data())
            let compose = ComposeOrchestrator(project: project, socket: socket)
            var unavailable = fixtureImage
            unavailable["variants"] = []
            await runtime.setImageLookupOverrides([alias: unavailable, primary: fixtureImage])
            let calls = Mutex([[String]]())
            if policy == "never" {
                do {
                    _ = try await compose.prepareImages(existing: [:], mode: .never) { args, _ in
                        calls.withLock { $0.append(args) }
                    }
                    Issue.record("missing alias was accepted with --no-build")
                } catch let error as APIError {
                    #expect(error.status == 404 && error.message.contains("pull_policy is never"))
                }
                #expect(calls.withLock { $0 }.isEmpty)
            }
            let images = try await compose.prepareImages(existing: [:], mode: .automatic) { arguments, input in
                #expect(input == nil)
                calls.withLock { $0.append(arguments) }
                await runtime.setImageLookupOverrides([alias: fixtureImage, primary: fixtureImage])
            }
            let build = try #require(project.services.first(where: { $0.name == "app" })?.build)
            #expect(calls.withLock { $0 } == [build.arguments(image: primary)])
            #expect(images["app"]?["Id"] == images["sidecar"]?["Id"] && images.count == 2)
        }
    }
}

@Test func composeBuildMergesCompatibleTagClaimsAndRejectsDifferentOwnersBeforeEffects() async throws {
    try await withComposeRecreationFixture { _, store, runtime, _, socket in
        func project(lastContext: String) throws -> ComposeProject {
            let services: JSON = [
                "a": ["image": "z-one", "build": ["context": "/one", "tags": ["common"]], "network_mode": "none"],
                "b": ["image": "z-two", "build": ["context": "/one", "tags": ["other"]], "network_mode": "none"],
                "c": [
                    "image": "z-three", "network_mode": "none",
                    "build": ["context": .string(lastContext), "tags": ["common:latest", "docker.io/library/other"]],
                ],
            ]
            return try ComposeProject(config: JSON.object(["name": "claims", "services": services]).data())
        }
        let calls = Mutex([[String]]())
        let execute: @Sendable ([String], Data?) async throws -> Void = { args, input in
            #expect(input == nil)
            calls.withLock { $0.append(args) }
        }
        let conflicting = ComposeOrchestrator(project: try project(lastContext: "/different"), socket: socket)
        for buildsOnly in [true, false] {
            do {
                _ = try await conflicting.prepareImages(
                    existing: [:], mode: .always, buildsOnly: buildsOnly, runDocker: execute)
                Issue.record("different sources claimed the same output")
            } catch let error as APIError {
                #expect(error.status == 400 && error.message.contains("conflicting Compose build definitions"))
            }
        }
        #expect(calls.withLock { $0 }.isEmpty && store.snapshot().containers.isEmpty)
        #expect(await runtime.imageLookups.isEmpty)
        let compatible = ComposeOrchestrator(project: try project(lastContext: "/one"), socket: socket)
        _ = try await compatible.prepareImages(existing: [:], mode: .always, buildsOnly: true, runDocker: execute)
        let commands = calls.withLock { $0 }
        let command = try #require(commands.first)
        #expect(commands.count == 1)
        let tags = zip(command, command.dropFirst()).filter { $0.0 == "--tag" }.map(\.1)
        #expect(Set(tags) == ["z-one", "z-two", "z-three", "common", "other"])
    }
}

/// The image is cached in FixtureRuntime. Running up with --no-build exercises
/// replacement and ownership through the real gateway without invoking Buildx.
private func cachedComposeApp(
    socket: String, revision: String = "one", built: Bool = true, mounts: [JSON] = [], volumes: JSON = [:]
) throws
    -> ComposeOrchestrator
{
    var service: JSON = [
        "image": "alpine:3.22", "pull_policy": "never",
        "network_mode": "none", "environment": ["REVISION": .string(revision)],
    ]
    if built { service["build"] = ["context": "/unused-build-context"] }
    if !mounts.isEmpty { service["volumes"] = .array(mounts) }
    let model: JSON = [
        "name": "resume",
        "volumes": volumes,
        "services": ["app": service],
    ]
    return try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
}

@Test func composeTargetOnlyVolumeSurvivesRecreationAndKeepsNamedVolumesSeparate() async throws {
    try await withComposeRecreationFixture { directory, store, runtime, _, socket in
        let rootfs = directory + "/image.ext4"
        try imageRootfs(rootfs)
        await runtime.setRootFilesystem(rootfs)
        let target = "/var/lib/db"
        var anonymous: JSON = ["type": "volume", "target": .string(target)]
        var named = anonymous
        named["source"] = "deps"
        let first = try cachedComposeApp(
            socket: socket, built: false, mounts: [named], volumes: ["deps": ["name": "resume_deps"]])
        let up = ComposeOperation.up(wait: true, build: .never)
        try await first.run(up)
        let namedMount = try #require(store.container("resume-app-1").mounts.first)
        try #require(!namedMount.anonymous && namedMount.name == "resume_deps")

        let second = try cachedComposeApp(socket: socket, built: false, mounts: [anonymous])
        try await second.run(up)
        let before = try store.container("resume-app-1")
        let volume = try #require(before.mounts.first)
        try #require(volume.anonymous && volume.name != namedMount.name && volume.filesystem == "ext4")
        try await second.run(up)
        #expect(try store.container("resume-app-1").id == before.id)
        let bytes = try EXT4.EXT4Reader(blockDevice: FilePath(volume.source)).readFile(at: "/nested/data.bin")
        try #require(bytes.count == 300_000)

        // The replacement image now declares this target too. A single previously written disk wins.
        var image = fixtureImage
        var variant = image["variants"].array[0]
        variant["config"]["config"]["Volumes"] = [target: [:]]
        image["variants"] = [variant]
        await runtime.setImageLookupOverrides(["alpine:3.22": image])
        await runtime.setRootFilesystem(nil)
        anonymous["read_only"] = true
        let third = try cachedComposeApp(socket: socket, revision: "three", built: false, mounts: [anonymous])
        try await third.run(up)
        let after = try store.container("resume-app-1")
        let inherited = try #require(after.mounts.first)
        #expect(after.id != before.id && after.mounts.count == 1)
        #expect(inherited.name == volume.name && inherited.anonymous && !inherited.rw)
        #expect(try EXT4.EXT4Reader(blockDevice: FilePath(inherited.source)).readFile(at: "/nested/data.bin") == bytes)

        // Explicitly switching back to a named mount preserves both disks. Only the named
        // project resource is removed by this version of down -v; the detached disk remains.
        try await first.run(up)
        let restored = try #require(store.container("resume-app-1").mounts.first)
        #expect(restored.name == namedMount.name && !restored.anonymous)
        try await first.run(.downWithVolumes)
        #expect(Set(store.snapshot().volumes.keys) == [volume.name])
        try store.removeVolume(volume.name)
    }
}

@Test func composeImageIdentityUsesSelectedManifestAndFallsBackForOlderContainers() {
    let manifest = "sha256:" + String(repeating: "a", count: 64)
    let changed = "sha256:" + String(repeating: "b", count: 64)
    var image: JSON = ["Id": "new-index", "ImageManifestDescriptor": ["digest": .string(manifest)]]
    var guest: JSON = ["Image": "old-index", "ImageManifestDescriptor": ["digest": .string(manifest)]]
    #expect(composeImageMatchesContainer(image, container: guest))
    image["ImageManifestDescriptor"]["digest"] = .string(changed)
    #expect(!composeImageMatchesContainer(image, container: guest))
    guest["ImageManifestDescriptor"] = .null
    #expect(!composeImageMatchesContainer(image, container: guest))
    guest["Image"] = "new-index"
    #expect(composeImageMatchesContainer(image, container: guest))
    #expect(composeImageMatchesContainer(nil, container: guest))
}

@Test func composeOrchestratorRecoversOwnedStageAndProtectsForeignStage() async throws {
    try await withComposeRecreationFixture { _, store, runtime, gateway, socket in
        let compose = try cachedComposeApp(socket: socket)
        let name = "resume-app-1"
        let stage = name + "-next"
        try await compose.run(.up(wait: true, build: .never))
        let first = try store.container(name)
        let rename = try Request(method: "POST", uri: "/containers/" + first.id + "/rename?name=" + stage)
        // Reproduce the gap after retiring the old container and before
        // promoting the staged container. The stage is the only running VM.
        try #require(await gateway.handle(rename).status == 204)
        try #require(try store.container(stage).id == first.id)
        try await compose.run(.up(wait: true, build: .never))
        #expect(try store.container(name).id == first.id)
        #expect(await runtime.createCount == 1 && store.snapshot().containers.count == 1)

        let foreign = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=" + stage,
                body: JSON.object(["Image": "alpine:3.22", "HostConfig": ["NetworkMode": "none"]]).data()))
        try #require(foreign.status == 201)
        let foreignID = try JSON.decode(foreign.body)["Id"].string
        for operation: ComposeOperation in [.up(wait: false, build: .never), .down] {
            do {
                try await compose.run(operation)
                Issue.record("accepted a staged name owned by another client")
            } catch let error as APIError {
                #expect(error.status == 409 && error.message.contains(stage))
            }
            #expect(try store.container(name).id == first.id)
            #expect(try store.container(stage).id == foreignID)
            #expect(try await runtime.container(first.runtimeName)["status"]["state"] == "running")
        }
        try #require(await gateway.handle(try Request(method: "DELETE", uri: "/containers/" + foreignID)).status == 204)
        try #require(await gateway.handle(rename).status == 204)
        try await compose.run(.down)
        #expect(store.snapshot().containers.isEmpty)
        #expect(try await runtime.containers().isEmpty)
    }
}

@Test func composeImageOnlyServiceChecksLocalImageBeforeReplacing() async throws {
    try await withComposeRecreationFixture { _, store, runtime, _, socket in
        let original = try cachedComposeApp(socket: socket, built: false)
        try await original.run(.up(wait: true))
        let first = try store.container("resume-app-1")
        var missing = fixtureImage
        missing["variants"] = []
        await runtime.setImageLookupOverrides(["alpine:3.22": missing])
        try await original.run(.up(wait: true))
        #expect(try store.container("resume-app-1").id == first.id)
        let changed = try cachedComposeApp(socket: socket, revision: "two", built: false)
        do {
            try await changed.run(.up(wait: true))
            Issue.record("recreated an image-only service without its required image")
        } catch let error as APIError {
            #expect(error.status == 404 && error.message.contains("pull_policy is never"))
        }
        #expect(try await containerState(runtime.container(first.runtimeName)) == "running")

        // The same tag now points at a new digest, while the running container still pins the old one.
        var previous = try await runtime.container(first.runtimeName)
        previous["configuration"]["image"]["descriptor"]["digest"] = "sha256:previous"
        await runtime.replaceSnapshot(first.runtimeName, with: previous)
        await runtime.setImageLookupOverrides(["alpine:3.22": fixtureImage])
        try await original.run(.up(wait: true))
        let replaced = try store.container("resume-app-1")
        #expect(replaced.id != first.id)
        try await original.run(.up(wait: true))
        #expect(try store.container("resume-app-1").id == replaced.id)
        try await original.run(.down)
    }
}

@Test(arguments: [true, false]) func composeOrchestratorRecreatePreservesAnonymousImageVolumeAndData(built: Bool)
    async throws
{
    try await withComposeRecreationFixture { directory, store, runtime, _, socket in
        var image = fixtureImage
        var variant = image["variants"].array[0]
        variant["config"]["config"]["Volumes"] = ["/var/lib/db": [:]]
        image["variants"] = [variant]
        await runtime.setImageLookupOverrides(["alpine:3.22": image])
        let rootfs = directory + "/source.ext4"
        try imageRootfs(rootfs)
        await runtime.setRootFilesystem(rootfs)
        let original = try cachedComposeApp(socket: socket, built: built)
        try await original.run(.up(wait: true, build: .never))
        let first = try store.container("resume-app-1")
        let volume = try #require(first.mounts.first { $0.destination == "/var/lib/db" })
        try #require(volume.anonymous && volume.filesystem == "ext4")
        let volumeRecord = try #require(store.snapshot().volumes[volume.name])
        #expect(volumeRecord["Labels"][anonymousVolumeLabel] == "")
        let proof = FilePath("/nested/data.bin")
        let expected = try EXT4.EXT4Reader(blockDevice: FilePath(volume.source)).readFile(at: proof)
        try #require(expected.count == 300_000)
        // A second copy-up cannot supply the bytes. The replacement must inherit
        // the original disk, while retiring the old VM releases its writer.
        await runtime.setRootFilesystem(nil)
        let changed = try cachedComposeApp(socket: socket, revision: "two", built: built)
        try await changed.run(.up(wait: true, build: .never))
        let second = try store.container("resume-app-1")
        #expect(second.id != first.id && store.snapshot().containers.count == 1)
        #expect(second.config["Env"].strings.contains("REVISION=two"))
        let retained = try #require(second.mounts.first { $0.destination == "/var/lib/db" })
        #expect(retained.anonymous && retained.name == volume.name && retained.source == volume.source)
        #expect(store.snapshot().volumes == [volume.name: volumeRecord])
        #expect(try EXT4.EXT4Reader(blockDevice: FilePath(retained.source)).readFile(at: proof) == expected)
        try await changed.run(.downWithVolumes)
        #expect(store.snapshot().containers.isEmpty && store.snapshot().volumes.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: retained.source))
    }
}

@Test func composeVolumesPersistUntilExplicitRemovalAndRejectReplacements() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let store = try Store(directory: root + "/state")
    let runtime = FixtureRuntime()
    await runtime.holdProcess(ControlledProcess())
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: root + "/docker.sock")
    let model: JSON = [
        "name": "demo", "volumes": ["shared": ["name": "demo_shared"]],
        "services": [
            "reader": [
                "image": "alpine", "network_mode": "none",
                "volumes": [["type": "volume", "source": "shared", "target": "/data", "read_only": true]],
            ]
        ],
    ]
    let compose = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: server.socket)
    do {
        try await compose.run(.up(wait: false))
        let source = try #require(store.snapshot().volumes["demo_shared"])
        let oldID = source["Labels"][composeVolumeInstanceLabel].string
        try #require(!oldID.isEmpty)
        let marker = URL(fileURLWithPath: source["Mountpoint"].string + "/marker")
        try Data("persist".utf8).write(to: marker)
        try await compose.run(.down)
        #expect(store.snapshot().containers.isEmpty)
        try await compose.run(.up(wait: true))
        #expect(try Data(contentsOf: marker) == Data("persist".utf8))
        try await compose.run(.downWithVolumes)
        #expect(store.snapshot().volumes.isEmpty && !FileManager.default.fileExists(atPath: marker.path))
        let stale = "dockair-volume-instance=demo_shared:" + oldID
        let create = try Request(method: "POST", uri: "/containers/create?" + stale, body: model.data())
        let missing = await gateway.handle(create)
        #expect(
            missing.status == 409
                && String(decoding: missing.body, as: UTF8.self).contains("is missing or has been replaced"))
        _ = try store.createVolume(name: "demo_shared")
        let replaced = await gateway.handle(create)
        #expect(
            replaced.status == 409
                && String(decoding: replaced.body, as: UTF8.self).contains("is missing or has been replaced"))
        let rejected = await gateway.handle(try Request(method: "DELETE", uri: "/volumes/demo_shared?" + stale))
        #expect(rejected.status == 409 && store.snapshot().volumes["demo_shared"] != nil)
        do {
            try await compose.run(.downWithVolumes)
            Issue.record("down -v removed a foreign volume")
        } catch let error as APIError {
            #expect(error.status == 409 && error.message.contains("belongs to another project"))
        }
        #expect(store.snapshot().volumes["demo_shared"] != nil)
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

func expectComposeFailure(_ status: Int, containing message: String, _ operation: () async throws -> Void)
    async throws
{
    do { try await operation() } catch let error as APIError {
        try #require(
            error.status == status && error.message.contains(message),
            "unexpected API \(error.status): \(error.message)")
        return
    }
    Issue.record("expected HTTP \(status) containing \(message)")
}

@Test func composeOrchestratorResumesAndProtectsForeignResources() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let store = try Store(directory: root + "/state")
    let runtime = FixtureRuntime()
    await runtime.holdProcess(ControlledProcess())
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: root + "/docker.sock")
    func executor(image: String = "alpine") throws -> ComposeOrchestrator {
        let model: JSON = [
            "name": "demo", "networks": ["default": ["name": "demo_default"]],
            "services": ["web": ["image": .string(image), "networks": ["default": nil]]],
        ]
        return try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: server.socket)
    }

    do {
        let compose = try executor()
        let collision = await gateway.handle(
            try Request(method: "POST", uri: "/networks/create", body: JSON.object(["Name": "demo_default"]).data()))
        try #require(collision.status == 201, "\(String(decoding: collision.body, as: UTF8.self))")
        try await expectComposeFailure(409, containing: "belongs to another project") {
            try await compose.run(.up(wait: false))
        }
        try await expectComposeFailure(409, containing: "belongs to another project") { try await compose.run(.down) }
        #expect(store.snapshot().networks.count == 1 && store.snapshot().containers.isEmpty)
        let removed = await gateway.handle(try Request(method: "DELETE", uri: "/networks/demo_default"))
        try #require(removed.status == 204, "\(String(decoding: removed.body, as: UTF8.self))")

        // A failed start leaves project-labelled state available to a later up or down.
        await runtime.setStartFailure(true)
        try await expectComposeFailure(502, containing: "fixture start failure") {
            try await compose.run(.up(wait: false))
        }
        let network = try #require(store.snapshot().networks.values.first)
        await runtime.setStartFailure(false)
        try await compose.run(.up(wait: true))
        let first = try #require(store.snapshot().containers.values.first)
        #expect(first.name == "demo-web-1")
        #expect(first.config["Labels"]["com.dockair.compose.project"].string == "demo")
        try await compose.run(.up(wait: true))
        #expect(store.snapshot().containers.keys.sorted() == [first.id])
        #expect(store.snapshot().networks.keys.sorted() == [network["ID"].string])
        let changed = try executor(image: "another:version")
        await runtime.setCreateFailure(true)
        try await expectComposeFailure(502, containing: "fixture create failure") {
            try await changed.run(.up(wait: true))
        }
        #expect(try store.container(first.id).name == "demo-web-1")
        #expect(try await containerState(runtime.container(first.runtimeName)) == "running")
        await runtime.setCreateFailure(false)
        let owned = try await runtime.container(first.runtimeName)
        var foreign = owned
        foreign["configuration"]["labels"] = ["io.dockair.id": "replacement"]
        await runtime.replaceSnapshot(first.runtimeName, with: foreign)
        try await expectComposeFailure(409, containing: "ownership") { try await compose.run(.down) }
        #expect(try await runtime.container(first.runtimeName) == foreign)
        await runtime.replaceSnapshot(first.runtimeName, with: owned)
        try await changed.run(.down)
        try await compose.run(.down)
        #expect(store.snapshot().networks.isEmpty && store.snapshot().containers.isEmpty)
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

@Test func composeVolumeDriverOptionsRejectDriftAndPreservePersistedDisks() async throws {
    try await withComposeRecreationFixture { _, store, _, _, socket in
        func project(_ options: JSON) throws -> ComposeOrchestrator {
            let config: JSON = [
                "name": "storage",
                "services": ["app": ["image": "alpine", "network_mode": "none"]],
                "volumes": ["db": ["name": "storage_db", "driver": "local", "driver_opts": options]],
            ]
            return try ComposeOrchestrator(project: ComposeProject(config: config.data()), socket: socket)
        }
        for options: JSON in [["type": "tmpfs"], ["type": "ext4", "size": "1M"], ["type": "directory", "size": "1G"]] {
            #expect(throws: APIError.self) { try project(options) }
        }
        let original = try project(["type": "ext4", "size": "64M"])
        try await original.run(.up(wait: false))
        let volume = try #require(store.snapshot().volumes["storage_db"])
        let disk = volume["Mountpoint"].string
        #expect(volume["Options"] == ["type": "ext4", "size": "64M"])
        let diskSize = try #require(try FileManager.default.attributesOfItem(atPath: disk)[.size] as? Int)
        #expect((64 << 20...128 << 20).contains(diskSize))
        let equivalent = try project(["type": "ext4", "size": "65536k"])
        try await equivalent.run(.up(wait: false))
        let id = try store.container("storage-app-1").id
        for options: JSON in [["type": "ext4", "size": "128M"], ["type": "directory"], [:]] {
            let changed = try project(options)
            try await expectComposeFailure(409, containing: "driver options have changed") {
                try await changed.run(.up(wait: false))
            }
            #expect(try store.container("storage-app-1").id == id)
            #expect(store.snapshot().volumes["storage_db"] == volume)
        }
        let changed = try project(["type": "directory"])
        try await changed.run(.down)
        #expect(store.snapshot().volumes["storage_db"] == volume)
        try await changed.run(.downWithVolumes)
        #expect(!FileManager.default.fileExists(atPath: disk))
        try await changed.run(.up(wait: false))
        let replacement = try #require(store.snapshot().volumes["storage_db"])
        #expect(replacement["Options"] == ["type": "directory"])
        #expect(replacement["Labels"][composeVolumeInstanceLabel] != volume["Labels"][composeVolumeInstanceLabel])
        try await changed.run(.downWithVolumes)
    }
}

@Test func composeVolumeDriverOptionsReuseLegacyAutomaticallyPromotedVolume() async throws {
    try await withComposeRecreationFixture { _, store, _, _, socket in
        let mount: JSON = ["type": "volume", "source": "db", "target": "/data"]
        let config: JSON = [
            "name": "legacy",
            "services": ["app": ["image": "alpine", "network_mode": "none", "volumes": [mount]]],
            "volumes": ["db": ["name": "legacy_db"]],
        ]
        var active = config
        active["services"]["backup"] = ["image": "alpine", "network_mode": "none", "volumes": [mount]]
        // Older Compose versions stored no driver declaration. The Engine may have chosen ext4 on first mount.
        _ = try store.createVolume(
            name: "legacy_db",
            labels: [
                "com.dockair.compose.project": "legacy", "com.dockair.compose.volume": "db",
                composeVolumeInstanceLabel: .string(newID()),
            ],
            options: ["type": "ext4", "size": "64M"])
        let volume = try #require(store.snapshot().volumes["legacy_db"])
        let project = try ComposeProject(config: config.data(), volumeUsageConfigs: [active.data()])
        #expect(project.sharedVolumeKeys == ["db"])
        let legacy = ComposeOrchestrator(project: project, socket: socket)
        try await legacy.run(.up(wait: false))
        #expect(store.snapshot().volumes["legacy_db"] == volume)
        try await legacy.run(.downWithVolumes)
    }
}

@Test func composeSharedVolumeSelectionSurvivesTargetedUpAndProjectRecreation() async throws {
    try await withComposeRecreationFixture { _, store, runtime, _, socket in
        var database = fixtureImage
        database["configuration"]["name"] = "docker.io/library/database:1"
        database["variants"] = [
            [
                "platform": ["os": "linux", "architecture": "arm64"], "size": 1,
                "config": [
                    "config": ["Cmd": ["serve"], "Volumes": ["/data": [:]]],
                    "rootfs": ["type": "layers", "diff_ids": []],
                ],
            ]
        ]
        await runtime.addImage(database)
        await runtime.setImageLookupOverrides(["database:1": database])
        let selected: JSON = [
            "name": "sharing", "volumes": ["disk": ["name": "custom_data"]],
            "services": [
                "redis": [
                    "image": "database:1", "network_mode": "none",
                    "volumes": [["type": "volume", "source": "disk", "target": "/data"]],
                ]
            ],
        ]
        var active = selected
        active["services"]["backup"] = [
            "image": "alpine", "network_mode": "none",
            "volumes": [["type": "volume", "source": "disk", "target": "/snapshot", "read_only": true]],
        ]
        let partial = try ComposeProject(config: selected.data(), volumeUsageConfigs: [active.data()])
        let full = try ComposeOrchestrator(project: ComposeProject(config: active.data()), socket: socket)
        try await ComposeOrchestrator(project: partial, socket: socket).run(.up(wait: false))
        let volume = try #require(store.snapshot().volumes["custom_data"])
        #expect(volume["Options"] == ["type": "directory"])
        #expect(volume["Labels"]["com.dockair.compose.volume-options"] == nil)
        #expect(!store.snapshot().undecidedVolumes.contains("custom_data"))
        let path = volume["Mountpoint"].string
        #expect(path.hasSuffix("/_data"))
        let file = URL(fileURLWithPath: path + "/record")
        let payload = Data("existing data".utf8)
        try payload.write(to: file)
        let redis = try store.container("sharing-redis-1")
        #expect(store.snapshot().containers.count == 1)
        try await full.run(.up(wait: false))
        #expect(try store.container("sharing-redis-1").id == redis.id)
        #expect(redis.mounts.first?.source == path)
        let backup = try store.container("sharing-backup-1")
        #expect(backup.mounts.first?.source == path && backup.mounts.first?.rw == false)
        try await full.run(.down)
        #expect(store.snapshot().volumes["custom_data"] == volume)
        try await full.run(.up(wait: false))
        #expect(try Data(contentsOf: file) == payload)
        try await full.run(.downWithVolumes)
        #expect(!FileManager.default.fileExists(atPath: path))
    }
}

@Test(.enabled(if: (try? executablePath("docker")) != nil && (try? executablePath("docker-compose")) != nil))
func composeSharedVolumeSelectionCLIUsesNamedProfilesAndPreservesDiskProjectStdin() async throws {
    try await withComposeRecreationFixture { directory, store, _, _, socket in
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let model = Data(
            """
            services:
              ordinary:
                image: alpine
                network_mode: none
              editor:
                image: alpine
                network_mode: none
                profiles: [tools]
                volumes: [data:/work]
              lint:
                image: alpine
                network_mode: none
                profiles: [tools]
                volumes: [data:/audit:ro]
            volumes:
              data: {}
            """.utf8)
        try model.write(to: URL(fileURLWithPath: directory + "/compose.yaml"))
        let environment = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("COMPOSE_") && !$0.key.hasPrefix("DOCKER_")
        }
        let cli = ProcessRunner(
            binary: root.appendingPathComponent(".build/debug/dockair").path, environment: environment)
        let base = ["compose", "--socket", socket, "--project-directory", directory, "-p", "profiledisk"]
        let openInput = Pipe()
        let marker = Data("used by the caller after compose".utf8)
        try openInput.fileHandleForWriting.write(contentsOf: marker)
        _ = try await cli.checked(
            base + ["up", "-d", "editor"], timeout: .seconds(12), stdin: openInput.fileHandleForReading)
        try openInput.fileHandleForWriting.close()
        #expect(try openInput.fileHandleForReading.readToEnd() == marker)
        #expect(store.snapshot().containers.values.map(\.name) == ["profiledisk-editor-1"])
        #expect(store.snapshot().volumes["profiledisk_data"]?["Options"] == ["type": "directory"])

        let piped = Pipe()
        try piped.fileHandleForWriting.write(contentsOf: model)
        try piped.fileHandleForWriting.close()
        _ = try await cli.checked(base + ["-f", "-", "up", "-d", "lint"], stdin: piped.fileHandleForReading)
        #expect(Set(store.snapshot().containers.values.map(\.name)) == ["profiledisk-editor-1", "profiledisk-lint-1"])
        let reduced = Data(
            """
            services:
              editor: {image: alpine, network_mode: none, profiles: [tools], volumes: [data:/work]}
            volumes: {data: {}}
            """.utf8)
        let downInput = Pipe()
        try downInput.fileHandleForWriting.write(contentsOf: reduced)
        try downInput.fileHandleForWriting.close()
        _ = try await cli.checked(
            base + ["-f", "-", "down", "--remove-orphans", "--volumes"], stdin: downInput.fileHandleForReading)
        #expect(store.snapshot().containers.values.map(\.name) == ["profiledisk-editor-1"])
        #expect(store.snapshot().volumes["profiledisk_data"] != nil)
        _ = try await cli.checked(base + ["--profile", "tools", "down", "--volumes"])
        #expect(store.snapshot().containers.isEmpty && store.snapshot().volumes.isEmpty)
    }
}

@Test func composeCapabilityRejectsMalformedLiveStatus() throws {
    let healthy: JSON = ["integration": "XPC", "runtime": "ready"]
    #expect(try composeEnginePodProject(status: healthy) == nil)
    var selected = healthy
    selected["enginePodProject"] = "project"
    #expect(try composeEnginePodProject(status: selected) == "project")
    selected["enginePodProject"] = true
    #expect(throws: APIError.self) { try composeEnginePodProject(status: selected) }
    #expect(throws: APIError.self) { try composeEnginePodProject(status: [:]) }
}

@Test(.enabled(if: (try? executablePath("docker")) != nil && (try? executablePath("docker-compose")) != nil))
func composeOfflineValidationStillReportsUnsupportedModelsBeforeAnUnavailableSocket() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let path = directory + "/compose.yaml"
    let source = """
        services:
          db:
            image: alpine
          app:
            image: alpine
            network_mode: service:db
        """
    try source.write(toFile: path, atomically: true, encoding: .utf8)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let cli = ProcessRunner(
        binary: root.appendingPathComponent(".build/debug/dockair").path,
        environment: ProcessInfo.processInfo.environment)
    let stale = directory + "/stale.sock"
    _ = try await ProcessRunner(binary: "/usr/bin/python3").checked(
        ["-c", "import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()", stale])
    for socket in [directory + "/missing.sock", stale, "/dev/null/dockair-audit.sock"] {
        let result = try await cli.run(["compose", "--socket", socket, "-p", "offlineaudit", "-f", path, "up", "-d"])
        #expect(result.code != 0)
        #expect(String(decoding: result.stderr, as: UTF8.self).contains("requires a shared Linux network namespace"))
    }
}

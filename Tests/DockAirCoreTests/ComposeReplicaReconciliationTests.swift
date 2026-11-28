import Foundation
import Synchronization
import Testing

@testable import DockAirCore

func withReplicaFixture(_ test: (Store, FixtureRuntime, Gateway, String) async throws -> Void) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory + "/state")
    let runtime = FixtureRuntime()
    await runtime.holdProcess(ControlledProcess())
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    do { try await test(store, runtime, gateway, server.socket) } catch {
        await server.stop()
        throw error
    }
    await server.stop()
}

private func replicaEngine(socket: String, count: Int, revision: String = "one", image: String = "alpine") throws
    -> ComposeOrchestrator
{
    let model: JSON = [
        "name": "replicas",
        "services": [
            "app": [
                "image": .string(image), "scale": .integer(Int64(count)), "network_mode": "none",
                "pull_policy": "never", "environment": ["REVISION": .string(revision)],
            ]
        ],
    ]
    return try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
}

@Test func composeReplicasScaleLegacyStartStopExecAndRecoverStagedReplacement() async throws {
    try await withReplicaFixture { store, runtime, gateway, socket in
        let one = try replicaEngine(socket: socket, count: 1)
        let three = try replicaEngine(socket: socket, count: 3)
        try await one.run(.up(wait: true))
        let legacy = try store.container("replicas-app-1")
        try store.update { snapshot in
            var labels = legacy.config["Labels"].object
            labels.removeValue(forKey: "com.dockair.compose.replica")
            snapshot.containers[legacy.id]?.config["Labels"] = .object(labels)
        }
        try await three.run(.up(wait: true))
        let ids = try (1...3).map { try store.container("replicas-app-\($0)").id }
        #expect(ids[0] == legacy.id)
        #expect(try store.container(ids[2]).config["Labels"]["com.dockair.compose.replica"] == "3")
        try await one.run(.stop())
        for id in ids {
            let record = try store.container(id)
            #expect(try await containerState(runtime.container(record.runtimeName)) == "exited")
        }
        try await one.run(.start(wait: true))
        #expect(try await one.runningContainerID(for: "app", index: 3) == ids[2])
        await #expect(throws: APIError.self) { _ = try await one.runningContainerID(for: "app", index: 0) }
        let service = try #require(one.project.services.first)
        #expect(try await one.runningWatchContainers(service) == ids)

        // Simulate an interrupted replacement whose old container has already been removed.
        let moved = await gateway.handle(
            try Request(method: "POST", uri: "/containers/\(ids[1])/rename?name=replicas-app-2-next"))
        try #require(moved.status == 204)
        await #expect(throws: APIError.self) { try await one.run(.start(wait: false)) }
        try await three.run(.up(wait: true))
        #expect(try store.container("replicas-app-2").id == ids[1])
        #expect(try store.container("replicas-app-3").id == ids[2])

        // A Watch rebuild keeps the indexes previously selected with --scale, even when the file still says one.
        let edited = try replicaEngine(socket: socket, count: 1, revision: "two")
        try await edited.run(.up(wait: true), selecting: ["app"], rebuilding: ["app"])
        let changed = try (1...3).map { try store.container("replicas-app-\($0)").id }
        #expect(Set(changed).isDisjoint(with: ids))
        try await edited.run(.up(wait: true))
        #expect(Set(store.snapshot().containers.keys) == [changed[0]])
        try await three.run(.down)
        #expect(store.snapshot().containers.isEmpty)
    }
}

@Test(arguments: ["replicas-app-3-next", "REPLICAS-App-3-Next"])
func composeReplicasDetectOccupiedNameBeforeScaleUpAndZeroSkipsImageResolution(foreignName: String) async throws {
    try await withReplicaFixture { store, _, gateway, socket in
        let one = try replicaEngine(socket: socket, count: 1)
        try await one.run(.up(wait: true))
        let original = try store.container("replicas-app-1")
        let foreign = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=" + foreignName,
                body: JSON.object(["Image": "alpine", "HostConfig": ["NetworkMode": "none"]]).data()))
        try #require(foreign.status == 201)
        let foreignID = try JSON.decode(foreign.body)["Id"].string
        let huge = try replicaEngine(socket: socket, count: Int.max, revision: "two")
        await #expect(throws: APIError.self) { try await huge.run(.up(wait: true)) }
        #expect(Set(store.snapshot().containers.keys) == [original.id, foreignID])
        try #require(await gateway.handle(try Request(method: "DELETE", uri: "/containers/" + foreignID)).status == 204)

        let zero = try replicaEngine(socket: socket, count: 0, image: "missing:unbuilt")
        try await zero.run(.up(wait: true))
        try await zero.run(.start(wait: true))
        #expect(store.snapshot().containers.isEmpty)
        try await one.run(.up(wait: true))
        #expect(try store.container("replicas-app-1").id != original.id)
        try await zero.run(.down)
        #expect(store.snapshot().containers.isEmpty)
    }
}

@Test(arguments: [false, true], [Int32(0), 19])
func composeReplicasUseFirstObservedMigrationExitForStartupAndProjectWait(startExisting: Bool, code: Int32) async throws
{
    try await withReplicaFixture { store, runtime, _, socket in
        var model: JSON = [
            "name": "jobs",
            "services": [
                "init": ["image": "alpine", "network_mode": "none", "scale": 2],
                "app": [
                    "image": "alpine", "network_mode": "none",
                    "depends_on": ["init": ["condition": "service_completed_successfully"]],
                ],
            ],
        ]
        let engine = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        let first = ControlledProcess()
        let second = ControlledProcess()
        await runtime.holdProcess(first)
        if startExisting {
            var initial = model
            initial["services"]["app"]["depends_on"]["init"]["condition"] = "service_started"
            let existing = try ComposeOrchestrator(project: ComposeProject(config: initial.data()), socket: socket)
            try await existing.run(.up(wait: true), selecting: nil, rebuilding: []) { service, id in
                if service.name == "init", try store.container(id).name == "jobs-init-1" {
                    await runtime.holdProcess(ControlledProcess())
                }
            }
            let job = try store.container("jobs-init-2")
            _ = try await existing.request("/containers/\(job.id)/stop", method: "POST")
            try await existing.run(.stop(services: ["app"]))
            await runtime.holdProcess(second)
        }
        let finished = Mutex(false)
        let startup = Task {
            defer { finished.withLock { $0 = true } }
            if startExisting {
                try await engine.run(.start(wait: true))
            } else {
                try await engine.run(.up(wait: true), selecting: nil, rebuilding: []) { service, id in
                    if service.name == "init", try store.container(id).name == "jobs-init-1" {
                        await runtime.holdProcess(second)
                    }
                }
            }
        }
        defer { startup.cancel() }
        try await eventually { await second.waitCount > 0 }
        await runtime.holdProcess(ControlledProcess())
        await second.finish(code)
        try await eventually { finished.withLock { $0 } }
        let sibling = try store.container("jobs-init-1")
        #expect(try await containerState(runtime.container(sibling.runtimeName)) == "running")
        #expect(try store.container("jobs-init-2").exitCode == code)
        if code == 0 {
            try await startup.value
            #expect(try await engine.runningContainerID(for: "app") == store.container("jobs-app-1").id)
        } else {
            try await expectComposeFailure(409, containing: "init exited with code 19") { try await startup.value }
            await #expect(throws: APIError.self) { _ = try await engine.runningContainerID(for: "app") }
        }
        // A sibling reaching the opposite outcome later cannot change that startup decision.
        await first.finish(code == 0 ? 19 : 0)
        try await eventually { try store.container(sibling.id).exitCode != nil }
        model["services"]["init"]["scale"] = 0
        let skipped = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        try await skipped.run(.up(wait: true))
        #expect(try await skipped.runningContainerID(for: "app") == store.container("jobs-app-1").id)
        #expect(store.snapshot().containers.count == 1)
        try await engine.run(.down)
    }
}

@Test(arguments: [false, true])
func composeServiceStartedOrdersAFastExitBeforeTheConsumer(wait: Bool) async throws {
    try await withReplicaFixture { store, runtime, _, socket in
        let model: JSON = [
            "name": "quick",
            "services": [
                "setup": ["image": "alpine", "network_mode": "none"],
                "app": [
                    "image": "alpine", "network_mode": "none",
                    "depends_on": ["setup": ["condition": "service_started"]],
                ],
            ],
        ]
        let engine = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        let setup = ControlledProcess()
        await runtime.holdProcess(setup)
        func up() async throws {
            try await engine.run(.up(wait: wait), selecting: nil, rebuilding: []) { service, id in
                if service.name == "setup" {
                    await runtime.holdProcess(ControlledProcess())
                    await setup.finish(23)
                    try await eventually { try store.container(id).exitCode == 23 }
                    let state = try await engine.request("/containers/\(id)/json")["State"]
                    try #require(state["Status"] == "exited" && state["ExitCode"] == 23)
                }
            }
        }
        if wait {
            try await expectComposeFailure(409, containing: "setup is exited, exit code 23") { try await up() }
        } else {
            try await up()
        }
        #expect(try await engine.runningContainerID(for: "app") == store.container("quick-app-1").id)
        try await engine.run(.down)
    }
}

@Test func composeReplicasRejectExclusiveVolumeBeforeCreatingAnAdditionalGuest() async throws {
    try await withReplicaFixture { store, runtime, _, socket in
        var model: JSON = [
            "name": "disk", "volumes": ["data": ["name": "disk_data"]],
            "services": [
                "app": [
                    "image": "alpine", "network_mode": "none",
                    "volumes": [["type": "volume", "source": "data", "target": "/data"]],
                ]
            ],
        ]
        // An older project can already own an automatically chosen ext4 volume without a driver-options label.
        _ = try store.createVolume(
            name: "disk_data",
            labels: [
                "com.dockair.compose.project": "disk", "com.dockair.compose.volume": "data",
                composeVolumeInstanceLabel: .string(newID()),
            ], options: ["type": "ext4", "size": "64M"])
        let initial = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        try await initial.run(.up(wait: true))
        let id = try await initial.runningContainerID(for: "app")
        let disk = try #require(store.snapshot().volumes["disk_data"])
        model["services"]["app"]["scale"] = 2
        model["services"]["app"]["command"] = ["false"]
        let updated = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        do {
            try await updated.run(.up(wait: true))
            Issue.record("attempted to share a Linux disk between two running VMs")
        } catch let error as APIError {
            #expect(error.status == 409 && error.message.contains("disk_data"))
        }
        #expect(await runtime.createCount == 1)
        #expect(try await initial.runningContainerID(for: "app") == id)
        #expect(store.snapshot().volumes["disk_data"] == disk)
        try await initial.run(.downWithVolumes)
    }
}

@Test func composeReplicasRejectWrongIndexOnExecAndAnonymousMountInheritance() async throws {
    try await withReplicaFixture { store, _, _, socket in
        let two = try replicaEngine(socket: socket, count: 2)
        try await two.run(.up(wait: true))
        let first = try store.container("replicas-app-1")
        let second = try store.container("replicas-app-2")
        let inherit = try Request(
            method: "POST", uri: "/containers/create?name=replicas-app-2-next&dockair-inherit-from=" + first.id)
        #expect(throws: APIError.self) {
            _ = try composeInheritedMounts(inherit, config: second.config, snapshot: store.snapshot())
        }
        try store.update { snapshot in
            snapshot.containers[second.id]?.config["Labels"]["com.dockair.compose.replica"] = "1"
        }
        await #expect(throws: APIError.self) { _ = try await two.runningContainerID(for: "app", index: 2) }
        await #expect(throws: APIError.self) { try await two.run(.down) }
        #expect(Set(store.snapshot().containers.keys) == [first.id, second.id])
        try store.update { snapshot in
            snapshot.containers[second.id]?.config["Labels"]["com.dockair.compose.replica"] = "2"
        }
        try await two.run(.down)
    }
}

@Test func composeReplicasRetryFailedRemovalAtTheSameIndex() async throws {
    try await withReplicaFixture { store, runtime, _, socket in
        let original = try replicaEngine(socket: socket, count: 3)
        try await original.run(.up(wait: true))
        let first = try store.container("replicas-app-1")
        let second = try store.container("replicas-app-2")
        let third = try store.container("replicas-app-3")
        let changed = try replicaEngine(socket: socket, count: 3, revision: "updated")
        await runtime.failDelete(second.runtimeName)
        await #expect(throws: APIError.self) { try await changed.run(.up(wait: true)) }
        let ready = try store.container("replicas-app-1")
        let staged = try store.container("replicas-app-2-next")
        #expect(ready.id != first.id)
        #expect(try store.container("replicas-app-2").id == second.id)
        #expect(try await changed.runningContainerID(for: "app", index: 3) == third.id)
        await runtime.allowDelete(second.runtimeName)
        try await changed.run(.up(wait: true))
        #expect(try await changed.runningContainerID(for: "app", index: 1) == ready.id)
        #expect(try await changed.runningContainerID(for: "app", index: 2) == staged.id)
        #expect(try await changed.runningContainerID(for: "app", index: 3) != third.id)
        #expect(store.snapshot().containers.count == 3)
        try await changed.run(.down)
    }
}

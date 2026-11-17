import Foundation
import Testing

@testable import DockAirCore

private func autoRemoveFixture(_ directory: String, legacyAnonymous: Bool = false) async throws -> (
    Store, Gateway, FixtureRuntime, ControlledProcess
) {
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let process = ControlledProcess()
    await runtime.holdProcess(process)
    await runtime.requireStoppedForDeletion()
    let gateway = Gateway(store: store, runtime: runtime)
    let response = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=automatic",
            body: JSON.object([
                "Image": "alpine:3.22", "Volumes": ["/anonymous": [:]],
                "HostConfig": [
                    "AutoRemove": true, "Mounts": [["Type": "volume", "Source": "named", "Target": "/named"]],
                ],
            ]).data()))
    #expect(response.status == 201)
    if legacyAnonymous {
        // Simulate a schema-1 host-backed anonymous volume from an older gateway.
        let record = try store.container("automatic")
        let mount = try #require(record.mounts.first(where: { $0.anonymous }))
        try FileManager.default.removeItem(atPath: mount.source)
        try FileManager.default.createDirectory(atPath: mount.source, withIntermediateDirectories: false)
        try store.update {
            $0.volumes[mount.name]?["Options"] = [:]
            let index = record.mounts.firstIndex(where: { $0.anonymous })!
            $0.containers[record.id]?.mounts[index].filesystem = nil
        }
    }
    return (store, gateway, runtime, process)
}

@Test func automaticRemovalRejectsRestartPolicies() throws {
    for policy in ["", "no"] {
        try validateCreate([
            "Image": "alpine:3.22", "HostConfig": ["AutoRemove": true, "RestartPolicy": ["Name": .string(policy)]],
        ])
    }
    for policy in ["always", "unless-stopped", "on-failure"] {
        #expect(throws: APIError.self) {
            try validateCreate([
                "Image": "alpine:3.22", "HostConfig": ["AutoRemove": true, "RestartPolicy": ["Name": .string(policy)]],
            ])
        }
    }
}

@Test func automaticRemovalWaitsForTeardownAndRetainsRegisteredExit() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (store, gateway, runtime, process) = try await autoRemoveFixture(directory)
    await gateway.reconcile()
    #expect(store.snapshot().containers.count == 1)  // Created is not exited.
    #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/automatic/start")).status == 204)
    let record = try store.container("automatic")
    let runID = try #require(record.runID)
    var response: Response? = await gateway.handle(
        try Request(method: "POST", uri: "/containers/automatic/wait?condition=next-exit"))
    #expect(response?.stream != nil)
    await process.finish(23)
    try await eventually { try store.container("automatic").exitCode == 23 }
    await gateway.reconcile()
    #expect(store.snapshot().containers.count == 1)  // Native VM teardown is pending.
    await runtime.stop("automatic", seconds: 0, signal: nil)
    await gateway.reconcile()
    #expect(store.snapshot().containers.isEmpty)
    #expect(await runtime.records.isEmpty)
    #expect(Set(store.snapshot().volumes.keys) == ["named"])
    let observations = await gateway.observedExits
    #expect(observations.code(runID) == 23)
    #expect(observations.runID(container: record.id) == nil)
    response = nil
    #expect(observations.code(runID) == nil)
    await gateway.closeStreams()
}

@Test func automaticRemovalRetriesStateSaveAfterNativeDeletion() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (store, gateway, runtime, process) = try await autoRemoveFixture(directory)
    #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/automatic/start")).status == 204)
    await process.finish(0)
    try await eventually { try store.container("automatic").exitCode == 0 }
    await runtime.stop("automatic", seconds: 0, signal: nil)
    let original = directory + "/state.json"
    let saved = directory + "/saved-state.json"
    try FileManager.default.moveItem(atPath: original, toPath: saved)
    try FileManager.default.createDirectory(atPath: original, withIntermediateDirectories: false)
    await gateway.reconcile()
    #expect(await runtime.records.isEmpty)
    #expect(store.snapshot().containers.count == 1)
    #expect(store.snapshot().volumes.count == 2)
    for volume in store.snapshot().volumes.values {
        #expect(FileManager.default.fileExists(atPath: volume["Mountpoint"].string))
    }
    try FileManager.default.removeItem(atPath: original)
    try FileManager.default.moveItem(atPath: saved, toPath: original)
    await gateway.reconcile()
    #expect(store.snapshot().containers.isEmpty)
    #expect(Set(store.snapshot().volumes.keys) == ["named"])
    await gateway.closeStreams()
}

@Test func automaticRemovalRecoversExitedContainersAndProtectsReplacementOwners() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (store, first, runtime, _) = try await autoRemoveFixture(directory)
    #expect(await first.handle(try Request(method: "POST", uri: "/containers/automatic/start")).status == 204)
    await first.closeStreams()
    await runtime.stop("automatic", seconds: 0, signal: nil)
    let original = try await runtime.container("automatic")
    var foreign = original
    foreign["configuration"]["labels"]["io.dockair.id"] = "foreign-owner"
    await runtime.replaceSnapshot("automatic", with: foreign)
    let gateway = Gateway(store: store, runtime: runtime)
    await gateway.reconcile()
    #expect(store.snapshot().containers.count == 1)
    #expect(await gateway.handle(try Request(method: "DELETE", uri: "/containers/automatic?force=1")).status == 409)
    #expect(try await runtime.container("automatic") == foreign)
    await runtime.replaceSnapshot("automatic", with: original)
    await gateway.reconcile()
    #expect(store.snapshot().containers.isEmpty)
    #expect(await runtime.records.isEmpty)
    await gateway.closeStreams()
}

@Test func automaticRemovalKeepsAnonymousVolumesSharedWithOtherContainers() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (store, gateway, runtime, process) = try await autoRemoveFixture(directory, legacyAnonymous: true)
    let volume = try #require(store.container("automatic").mounts.first(where: { $0.anonymous }))
    let other = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=sharing",
            body: JSON.object([
                "Image": "alpine:3.22",
                "HostConfig": ["Mounts": [["Type": "volume", "Source": .string(volume.name), "Target": "/shared"]]],
            ]).data()))
    #expect(other.status == 201)
    #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/automatic/start")).status == 204)
    await process.finish(0)
    try await eventually { try store.container("automatic").exitCode == 0 }
    await runtime.stop("automatic", seconds: 0, signal: nil)
    await gateway.reconcile()
    #expect(store.snapshot().containers.count == 1)
    #expect(store.snapshot().volumes[volume.name] != nil)
    #expect(FileManager.default.fileExists(atPath: volume.source))
    await gateway.closeStreams()
}

@Test func logTailAcceptsTestcontainersAllLogsForm() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (_, gateway, _, _) = try await autoRemoveFixture(directory)
    for tail in ["-1", "all", "0", "5"] {
        let response = await gateway.handle(
            try Request(method: "GET", uri: "/containers/automatic/logs?stdout=1&tail=" + tail))
        #expect(response.status == 200)
        #expect(response.stream != nil)
    }
    for tail in ["-2", "nan"] {
        #expect(
            await gateway.handle(try Request(method: "GET", uri: "/containers/automatic/logs?stdout=1&tail=" + tail))
                .status == 400)
    }
    #expect(
        await gateway.handle(try Request(method: "GET", uri: "/containers/automatic/logs?stdout=1&since=253402300799"))
            .status
            == 501)
    await gateway.closeStreams()
}

@Test func removalWaitersReceiveCompletionAndReleaseRetiredRuns() {
    let observations = ExitObservations()
    var waiter: ExitObservations.Waiter? = observations.wait(container: "test")
    #expect(waiter?.removal.finished == false)
    observations.started(container: "test", runID: "run")
    observations.finish("run", code: 17)
    #expect(waiter?.removal.finished == false)
    observations.retire(container: "test", exitCode: 17)
    #expect(waiter?.removal.finished == true)
    #expect(waiter?.removal.code == 17)
    #expect(observations.code("run") == 17)
    waiter = nil
    #expect(observations.code("run") == nil)
    let unknown = observations.wait(container: "unknown")
    observations.retire(container: "unknown", exitCode: nil)
    #expect(unknown.removal.finished)
    #expect(unknown.removal.code == nil)
}

import Darwin
import Foundation
import Testing

@testable import DockAirCore

@Test func ttyInputSurvivesGatewayLifetimeAndRejectsReplacedPaths() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let original = try ConsoleSession(openStdin: true, persistentDirectory: directory)
    let id = try #require(await original.terminalID)
    let reader = try #require(await original.stdin)
    // Stand in for the runtime's independent, transferred descriptor.
    let runtimeReader = FileHandle(fileDescriptor: dup(reader.fileDescriptor), closeOnDealloc: true)
    defer { try? runtimeReader.close() }
    await original.connected(FixtureProcess())
    await original.finish(preservingTerminal: true)
    let restored = try ConsoleSession(openStdin: true, persistentDirectory: directory, recovering: id)
    await restored.connected(FixtureProcess())
    try await restored.write(Data("reconnected".utf8))
    #expect(try await readChunk(runtimeReader) == Data("reconnected".utf8))
    let path = try ConsoleInput.path(directory: directory, id: id)
    await restored.finish()
    #expect(!FileManager.default.fileExists(atPath: path))
    #expect(throws: (any Error).self) {
        _ = try ConsoleInput(directory: directory, id: id, recovering: true)
    }
    try Data("untouched".utf8).write(to: URL(fileURLWithPath: path))
    #expect(throws: (any Error).self) {
        _ = try ConsoleInput(directory: directory, id: id, recovering: true)
    }
    ConsoleInput.remove(directory: directory, id: id)
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("untouched".utf8))
    let linkID = newID()
    let link = try ConsoleInput.path(directory: directory, id: linkID)
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: path)
    #expect(throws: (any Error).self) {
        _ = try ConsoleInput(directory: directory, id: linkID, recovering: true)
    }
    #expect(throws: (any Error).self) {
        _ = try ConsoleInput(directory: directory, id: "../state.json", recovering: true)
    }
}

@Test func recoversRunningContainersAndObservesTheirExit() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let process = ControlledProcess()
    await runtime.holdProcess(process)
    let first = Gateway(store: store, runtime: runtime)
    let created = await first.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=recovered",
            body: JSON.object([
                "Image": "alpine:3.22", "Tty": true, "Labels": ["image": "wrong", "exitCode": "wrong", "team": "ci"],
            ]).data()))
    #expect(created.status == 201)
    #expect(await first.handle(try Request(method: "POST", uri: "/containers/recovered/start")).status == 204)
    let record = try store.container("recovered")
    await first.closeStreams()
    let gateway = Gateway(store: store, runtime: runtime)
    await gateway.reconcile()
    await gateway.reconcile()
    #expect(await runtime.reconnectCount == 1)
    #expect(try store.container("recovered").runID == record.runID)
    #expect(
        await gateway.handle(try Request(method: "POST", uri: "/containers/recovered/resize?h=31&w=107")).status == 200)
    #expect(await process.sizes == [[31, 107]])
    // Native wait can finish before its snapshot moves out of running/stopping.
    await process.finish(23)
    try await eventually { try store.container("recovered").exitCode == 23 }
    let inspected = await gateway.handle(try Request(method: "GET", uri: "/containers/recovered/json"))
    let state = try JSON.decode(inspected.body)["State"]
    #expect(state["Status"].string == "exited")
    #expect(!state["Running"].bool)
    #expect(state["ExitCode"].int == 23)
    let exits = await gateway.eventHistory.events.filter { $0["Action"] == "die" }
    #expect(
        exits.map { $0["Actor"] } == [
            [
                "ID": .string(record.id),
                "Attributes": ["name": "recovered", "image": "alpine:3.22", "exitCode": "23", "team": "ci"],
            ]
        ])
    let waited = await gateway.handle(try Request(method: "POST", uri: "/containers/recovered/wait"))
    #expect(try JSON.decode(waited.body)["StatusCode"].int == 23)
    await gateway.closeStreams()
}

@Test func reconciliationRejectsReplacedContainersAndStaleCompletions() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let oldProcess = ControlledProcess()
    await runtime.holdProcess(oldProcess)
    let gateway = Gateway(store: store, runtime: runtime)
    #expect(
        await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=changed",
                body: JSON.object(["Image": "alpine:3.22"]).data())
        ).status == 201)
    #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/changed/start")).status == 204)
    let old = try store.container("changed")
    var snapshot = try await runtime.container("changed")
    snapshot["status"] = ["state": "running", "startedDate": "2026-09-09T15:00:00.000Z"]
    await runtime.replaceSnapshot("changed", with: snapshot)
    let newProcess = ControlledProcess()
    await runtime.holdProcess(newProcess)
    await gateway.reconcile()
    #expect(try store.container("changed").runID != old.runID)
    await oldProcess.finish(99)
    await runtime.stop("changed", seconds: 0, signal: nil)
    await newProcess.finish(17)
    try await eventually { try store.container("changed").exitCode == 17 }
    #expect(try store.container("changed").observedStart == "2026-09-09T15:00:00.000Z")
    let count = await runtime.reconnectCount
    snapshot["configuration"] = ["labels": ["io.dockair.id": "someone-else"]]
    snapshot["status"] = ["state": "running", "startedDate": "2026-09-09T16:00:00.000Z"]
    await runtime.replaceSnapshot("changed", with: snapshot)
    await gateway.reconcile()
    #expect(await runtime.reconnectCount == count)
    #expect(try store.container("changed").exitCode == 17)
    let starts = await gateway.eventHistory.events.filter { $0["Action"] == "start" }
    #expect(starts.count == 2)
    #expect(
        starts.last?["Actor"] == [
            "ID": .string(old.id),
            "Attributes": ["image": "alpine:3.22", "name": "changed", "io.dockair.observation": "reconciled"],
        ])
    let dies = await gateway.eventHistory.events.filter { $0["Action"] == "die" }
    #expect(dies.map { $0["Actor"]["Attributes"]["exitCode"] } == ["17"])
    await gateway.closeStreams()
}

@Test func interruptedObserversFailWaitersAndCanReconnect() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let failing = ControlledProcess()
    await runtime.holdProcess(failing)
    let gateway = Gateway(store: store, runtime: runtime)
    #expect(
        await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=interrupted",
                body: JSON.object(["Image": "alpine:3.22"]).data())
        ).status == 201)
    #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/interrupted/start")).status == 204)
    let record = try store.container("interrupted")
    let runID = try #require(record.runID)
    await failing.fail()
    let observations = await gateway.observedExits
    try await eventually { observations.failure(runID) != nil }
    #expect(try store.container("interrupted").exitCode == nil)
    let recovered = ControlledProcess()
    await runtime.holdProcess(recovered)
    await gateway.reconcile()
    await runtime.stop("interrupted", seconds: 0, signal: nil)
    await recovered.finish(7)
    try await eventually { try store.container("interrupted").exitCode == 7 }
    #expect(observations.failure(runID) == nil)
    await gateway.closeStreams()
}

/// The limit is wide because the suite runs in parallel, and other programs can keep the disk busy as well.
func eventually(timeout: Duration = .seconds(30), _ condition: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while try await !condition() {
        guard ContinuousClock.now < deadline else { throw APIError(500, "condition timed out") }
        try await Task.sleep(for: .milliseconds(5))
    }
}

@Test func releasingStoreUnlocksInheritedFileDescription() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    var inherited: Int32 = -1
    defer { if inherited >= 0 { close(inherited) } }
    do {
        let store = try Store(directory: directory)
        var lock = stat()
        #expect(lstat(directory + "/daemon.lock", &lock) == 0)
        // dup and fork both retain the same open-file description and flock.
        // Find this test's descriptor without exposing Store's private state.
        for fd in 0..<getdtablesize() {
            var info = stat()
            if fstat(fd, &info) == 0, info.st_dev == lock.st_dev, info.st_ino == lock.st_ino {
                inherited = dup(fd)
                break
            }
        }
        #expect(inherited >= 0)
        #expect(store.snapshot().schema == 1)
    }
    // Reopen while the inherited descriptor still holds the old description.
    let reopened = try Store(directory: directory)
    #expect(reopened.snapshot().schema == 1)
}

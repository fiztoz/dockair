import Foundation
import Testing

@testable import DockAirCore

private struct PruneFixture: Sendable {
    let directory: String
    let store: Store
    let runtime: FixtureRuntime
    let gateway: Gateway

    func create(_ name: String, labels: JSON = [:], extra: JSON = [:]) async throws -> String {
        var config: JSON = [
            "Image": "alpine:3.22", "Labels": labels,
            "HostConfig": ["Memory": 268_435_456, "RestartPolicy": ["Name": "no"]],
        ]
        for (key, value) in extra.object { config[key] = value }
        let response = await gateway.handle(
            try Request(method: "POST", uri: "/containers/create?name=" + name, body: config.data()))
        try #require(response.status == 201)
        return try JSON.decode(response.body)["Id"].string
    }

    func prune(_ filters: JSON? = nil, prefix: String = "") async throws -> Response {
        let query = try filters.map { "?filters=" + (try pruneQuery($0)) } ?? ""
        return await gateway.handle(try Request(method: "POST", uri: prefix + "/containers/prune" + query))
    }

    func nativeState(_ id: String, _ state: String) async throws {
        let name = try store.container(id).runtimeName
        var native = try await runtime.container(name)
        native["status"]["state"] = .string(state)
        await runtime.replaceSnapshot(name, with: native)
    }
}

private func pruneQuery(_ filters: JSON) throws -> String {
    let text = String(decoding: try filters.data(), as: UTF8.self)
    return try #require(text.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
}

private func withPruneFixture(_ body: (PruneFixture) async throws -> Void) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    // Consume startup supervision before constructing selection controls.
    await gateway.reconcile()
    do {
        try await body(PruneFixture(directory: directory, store: store, runtime: runtime, gateway: gateway))
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

private func pruneDeleted(_ response: Response) throws -> [String] {
    try #require(response.status == 200)
    let json = try JSON.decode(response.body)
    try #require(Set(json.object.keys) == Set(["ContainersDeleted", "SpaceReclaimed"]))
    try #require(json["ContainersDeleted"].array.count == json["ContainersDeleted"].strings.count)
    #expect(json["SpaceReclaimed"] == .integer(0))
    return json["ContainersDeleted"].strings
}

extension Gateway {
    fileprivate func pruneTestEvents() -> (String, AsyncStream<JSON>) {
        let id = newID()
        let (stream, continuation) = AsyncStream<JSON>.makeStream(bufferingPolicy: .bufferingOldest(32))
        subscribers[id] = EventSubscriber(include: { _ in true }, continuation: continuation)
        return (id, stream)
    }

    fileprivate func finishPruneTestEvents(_ id: String) { subscribers.removeValue(forKey: id)?.continuation.finish() }

    fileprivate func pruneTestWaiter(_ id: String) -> ExitObservations.Waiter {
        observedExits.wait(container: id)
    }

    fileprivate func pruneTestSchedule(_ id: String) {
        restartDeadlines[id] = .distantFuture
        restartBackoff[id] = 8
    }
}

private func pruneEvents(_ stream: AsyncStream<JSON>) async -> [JSON] {
    var result: [JSON] = []
    for await event in stream { result.append(event) }
    return result
}

@Test(arguments: ["", "/v1.41", "/v1.42", "/v1.43", "/v1.44", "/v1.45"])
func containerPruneSupportedRoutesAreIdempotent(prefix: String) async throws {
    try await withPruneFixture { f in
        let id = try await f.create("prune-route")
        #expect(try pruneDeleted(try await f.prune(prefix: prefix)) == [id])
        #expect(f.store.snapshot().containers.isEmpty)
        #expect(try pruneDeleted(try await f.prune(prefix: prefix)).isEmpty)
        let summaries = await f.gateway.eventHistory.events.filter {
            $0["Type"] == "container" && $0["Action"] == "prune"
        }
        #expect(summaries.count == 2)
        #expect(summaries.allSatisfy { $0["Actor"] == ["ID": "", "Attributes": ["reclaimed": "0"]] })
        #expect(await f.runtime.forcedDeletes.isEmpty)
        #expect(await f.runtime.startCount == 0)
    }
}

@Test(arguments: [
    (JSON.object(["label": ["team=blue", "tier=api"]]), ["both"]),
    (JSON.object(["label": ["team"]]), ["both", "neither", "only-team"]),
    (JSON.object(["label": ["empty="]]), ["both"]),
    (JSON.object(["label": ["token=a=b"]]), ["both"]),
    (JSON.object(["label": ["absent="]]), []),
    (JSON.object(["label": ["team=blue": true, "tier=api": false]]), ["both", "only-team"]),
    (JSON.object(["label": ["team=red": false]]), ["both", "neither", "only-team", "only-tier"]),
    (JSON.object(["label": []]), ["both", "neither", "only-team", "only-tier"]),
])
func containerPrunePositiveLabelsUseConjunction(filters: JSON, names: [String]) async throws {
    try await withPruneFixture { f in
        let ids = try await pruneLabelPopulation(f)
        let expected = names.compactMap { ids[$0] }.sorted()
        #expect(try pruneDeleted(try await f.prune(filters)) == expected)
        #expect(Set(f.store.snapshot().containers.keys) == Set(ids.values).subtracting(expected))
        #expect(await f.runtime.forcedDeletes.isEmpty)
    }
}

@Test(arguments: [
    (JSON.object(["label!": ["team=blue", "tier=api"]]), ["neither", "only-team", "only-tier"]),
    (JSON.object(["label": ["team=blue"], "label!": ["tier=api"]]), ["only-team"]),
    (JSON.object(["label!": ["empty="]]), ["neither", "only-team", "only-tier"]),
    (JSON.object(["label!": ["absent="]]), ["both", "neither", "only-team", "only-tier"]),
    (JSON.object(["label!": ["token=a=b"]]), ["neither", "only-team", "only-tier"]),
    (JSON.object(["label!": ["team=blue": true, "tier=api": false]]), ["neither", "only-tier"]),
    (JSON.object(["label!": []]), []),
    (JSON.object(["label!": [:]]), []),
    (JSON.object(["label!": ["team=blue": false]]), []),
])
func containerPruneNegativeLabelsExcludeTheEntireMatchingGroup(filters: JSON, names: [String]) async throws {
    try await withPruneFixture { f in
        let ids = try await pruneLabelPopulation(f)
        let expected = names.compactMap { ids[$0] }.sorted()
        #expect(try pruneDeleted(try await f.prune(filters)) == expected)
        #expect(Set(f.store.snapshot().containers.keys) == Set(ids.values).subtracting(expected))
    }
}

private func pruneLabelPopulation(_ f: PruneFixture) async throws -> [String: String] {
    var ids: [String: String] = [:]
    ids["both"] = try await f.create("both", labels: ["team": "blue", "tier": "api", "empty": "", "token": "a=b"])
    ids["only-team"] = try await f.create("only-team", labels: ["team": "blue"])
    ids["only-tier"] = try await f.create("only-tier", labels: ["tier": "api"])
    ids["neither"] = try await f.create("neither", labels: ["team": "red"])
    return ids
}

@Test func containerPruneValidatesTheWholeRequestBeforeDeleting() async throws {
    try await withPruneFixture { f in
        let id = try await f.create("prune-validation")
        var cases: [(String, Data, Int)] = [
            ("?filters=%7B", Data(), 400),
            ("?filters=null", Data(), 400),
            ("?filters=%5B%5D", Data(), 400),
            ("?filters=%7B%7D&filters=%7B%7D", Data(), 400),
            ("?unknown=1", Data(), 400),
            ("?force=true", Data(), 400),
            ("?v=true", Data(), 400),
            ("", Data("{}".utf8), 400),
        ]
        let invalidFilters: [JSON] = [
            ["label": "team"], ["label": [1]], ["label": ["team": "true"]],
            ["label": [""]], ["label": ["=value"]], ["label!": [""]], ["label!": ["=value"]],
        ]
        for filter in invalidFilters {
            cases.append(("?filters=" + (try pruneQuery(filter)), Data(), 400))
        }
        let unsupportedFilters: [JSON] = [
            ["status": ["exited"]], ["label": ["team"], "unknown": ["x"]],
        ]
        for filter in unsupportedFilters {
            cases.append(("?filters=" + (try pruneQuery(filter)), Data(), 501))
        }
        for (query, body, status) in cases {
            let response = await f.gateway.handle(
                try Request(method: "POST", uri: "/containers/prune" + query, body: body))
            #expect(response.status == status)
            #expect(f.store.snapshot().containers[id] != nil)
            #expect(await f.runtime.deleteAttempts.isEmpty)
        }
    }
}

@Test(arguments: ["946684800", "2000-01-01T00:00:00Z", "2000-01-01T07:00:00+07:00"])
func containerPruneUntilIsInclusiveAndUsesCreationTime(cutoff: String) async throws {
    try await withPruneFixture { f in
        var ids: [String] = []
        for (name, created, label) in [
            ("until-before", "1999-12-31T23:59:59.999999999Z", "until"),
            ("until-equal", "2000-01-01T00:00:00Z", "until"),
            ("until-after", "2000-01-01T00:00:00.000000001Z", "until"),
            ("until-invalid", "not-a-date", "until"),
            ("until-other-label", "1999-12-31T23:59:59Z", "other"),
        ] {
            let id = try await f.create(name, labels: ["purpose": .string(label)])
            try f.store.update {
                $0.containers[id]?.created = created
                $0.containers[id]?.finishedAt = "2099-01-01T00:00:00Z"
            }
            ids.append(id)
        }
        let response = try await f.prune(["until": [.string(cutoff)], "label": ["purpose=until"]])
        #expect(try pruneDeleted(response) == Array(ids.prefix(2)).sorted())
        #expect(Set(f.store.snapshot().containers.keys) == Set(ids.dropFirst(2)))
        #expect(await f.runtime.deleteAttempts.count == 2)
        // Unknown creation metadata is retained only while an age filter applies.
        #expect(try pruneDeleted(try await f.prune(["label": ["purpose=until"]])) == [ids[2], ids[3]].sorted())
        #expect(f.store.snapshot().containers.keys.sorted() == [ids[4]])
        #expect(await f.runtime.forcedDeletes.isEmpty)
    }
}

@Test func containerPruneUntilValidatesAllValuesBeforeDeletion() async throws {
    try await withPruneFixture { f in
        let id = try await f.create("until-invalid-query")
        try f.store.update { $0.containers[id]?.created = "2000-01-01T00:00:00Z" }
        let cases: [JSON] = [
            ["until": []], ["until": [:]], ["until": ["1h": false]], ["until": [""]],
            ["until": ["NaN"]], ["until": ["1h", "2h"]], ["until": ["2000-02-30Z"]],
            ["until": ["1h", "bad"], "label": ["anything"]], ["until": "1h"], ["until": [1]],
        ]
        for filters in cases {
            #expect((try await f.prune(filters)).status == 400)
            #expect(f.store.snapshot().containers[id] != nil)
            #expect(await f.runtime.deleteAttempts.isEmpty)
        }
        #expect((try await f.prune(["until": ["1h"], "status": ["exited"]])).status == 501)
        #expect(await f.runtime.deleteAttempts.isEmpty)
        #expect(try pruneDeleted(try await f.prune(["until": ["946684800": true, "bad": false]])) == [id])
    }
}

@Test func containerPruneSelectsOnlyQuiescentOwnedManagedContainers() async throws {
    try await withPruneFixture { f in
        await f.runtime.requireStoppedForDeletion()
        let created = try await f.create("prune-created")
        let exited = try await f.create("prune-exited")
        let dead = try await f.create("prune-dead")
        let deadName = try f.store.container(dead).runtimeName
        // FixtureRuntime has no removeContainer helper in this checkout.
        try await f.runtime.delete(deadName, force: false)
        try f.store.update {
            $0.containers[exited]?.exitCode = 7
            $0.containers[dead]?.exitCode = 9
        }
        var controls: [String] = []
        for state in ["running", "starting", "stopping", "paused", "unknown", ""] {
            let id = try await f.create("control-" + (state.isEmpty ? "empty" : state))
            try await f.nativeState(id, state)
            controls.append(id)
        }
        let pending = try await f.create("control-pending")
        try f.store.update { $0.containers[pending]?.restartPending = true }
        await f.gateway.pruneTestSchedule(pending)
        controls.append(pending)
        let active = try await f.create("control-observer")
        let process = ControlledProcess()
        await f.runtime.holdProcess(process)
        try #require(
            await f.gateway.handle(try Request(method: "POST", uri: "/containers/\(active)/start")).status == 204)
        await f.runtime.stop(try f.store.container(active).runtimeName, seconds: 0, signal: nil)
        try #require(await f.gateway.monitors[active] != nil)
        controls.append(active)
        let foreign = try await f.create("control-foreign")
        let foreignName = try f.store.container(foreign).runtimeName
        var replacement = try await f.runtime.container(foreignName)
        replacement["configuration"]["labels"]["io.dockair.id"] = "another-owner"
        await f.runtime.replaceSnapshot(foreignName, with: replacement)
        controls.append(foreign)
        var untracked = replacement
        untracked["id"] = "native-untracked"
        await f.runtime.replaceSnapshot("native-untracked", with: untracked)
        let beforeAttempts = await f.runtime.deleteAttempts.count
        #expect(try pruneDeleted(try await f.prune()) == [created, exited, dead].sorted())
        #expect(Set(f.store.snapshot().containers.keys) == Set(controls))
        #expect(try await f.runtime.container(foreignName) == replacement)
        #expect(try await f.runtime.container("native-untracked") == untracked)
        let attempted = await f.runtime.deleteAttempts
        #expect(Set(attempted.dropFirst(beforeAttempts)) == Set(["prune-created", "prune-exited", deadName]))
        #expect(await f.runtime.forcedDeletes.isEmpty)
        #expect(await f.runtime.startCount == 1)
        #expect(try f.store.container(pending).restartPending)
        #expect(await f.gateway.restartDeadlines[pending] == .distantFuture)
    }
}

@Test func containerPruneRetainsNamedAndAnonymousVolumesEvenWithAutoRemove() async throws {
    try await withPruneFixture { f in
        let volume = await f.gateway.handle(
            try Request(method: "POST", uri: "/volumes/create", body: JSON.object(["Name": "prune-kept"]).data()))
        try #require(volume.status == 201 || volume.status == 200)
        let id = try await f.create(
            "prune-volumes",
            extra: [
                "Volumes": ["/anonymous": [:]],
                "HostConfig": ["Memory": 268_435_456, "AutoRemove": true, "Binds": ["prune-kept:/named"]],
            ])
        let mounts = try f.store.container(id).mounts
        try #require(mounts.contains { $0.anonymous })
        try #require(mounts.contains { $0.name == "prune-kept" && !$0.anonymous })
        let volumes = f.store.snapshot().volumes
        #expect(try pruneDeleted(try await f.prune()) == [id])
        #expect(f.store.snapshot().volumes == volumes)
        for mount in mounts where mount.type == "volume" {
            #expect(FileManager.default.fileExists(atPath: mount.source))
        }
    }
}

@Test func containerPruneNativeFailureStopsAfterCommittedEarlierRemoval() async throws {
    try await withPruneFixture { f in
        var ids: [String] = []
        for index in 0..<3 { ids.append(try await f.create("prune-failure-\(index)")) }
        ids.sort()
        let names = try ids.map { try f.store.container($0).runtimeName }
        await f.runtime.failDelete(names[1])
        let (subscription, stream) = await f.gateway.pruneTestEvents()
        let response = try await f.prune()
        #expect(response.status == 502)
        #expect(Set(f.store.snapshot().containers.keys) == Set(ids.dropFirst()))
        #expect(await f.runtime.deleteAttempts == Array(names.prefix(2)))
        #expect(await f.runtime.records[names[0]] == nil)
        #expect(await f.runtime.records[names[1]] != nil)
        #expect(await f.runtime.records[names[2]] != nil)
        #expect(await f.runtime.forcedDeletes.isEmpty)
        await f.gateway.finishPruneTestEvents(subscription)
        let events = await pruneEvents(stream)
        #expect(events.map { $0["Action"].string } == ["destroy"])
        #expect(events.map { $0["Actor"]["ID"].string } == [ids[0]])
    }
}

@Test(arguments: [false, true])
func containerPruneFailedSaveRetainsMetadataAndWaiterUntilRetry(replacementRun: Bool) async throws {
    try await withPruneFixture { f in
        let id = try await f.create("prune-save-failure")
        let before = try f.store.container(id)
        let originalNative = try await f.runtime.container(before.runtimeName)
        let waiter = await f.gateway.pruneTestWaiter(id)
        let (subscription, stream) = await f.gateway.pruneTestEvents()
        let path = f.directory + "/state.json"
        let durable = try Data(contentsOf: URL(fileURLWithPath: path))
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        #expect((try await f.prune()).status == 500)
        #expect(try JSON.encode(f.store.container(id)) == JSON.encode(before))
        #expect(await f.runtime.records[before.runtimeName] == nil)
        #expect(!waiter.removal.finished)
        await f.gateway.finishPruneTestEvents(subscription)
        #expect(await pruneEvents(stream).isEmpty)
        try FileManager.default.removeItem(atPath: path)
        try durable.write(to: URL(fileURLWithPath: path))
        if replacementRun {
            var replacement = originalNative
            replacement["status"]["startedDate"] = "2026-10-08T00:00:00Z"
            await f.runtime.replaceSnapshot(before.runtimeName, with: replacement)
        }
        let (retrySubscription, retryStream) = await f.gateway.pruneTestEvents()
        #expect(try pruneDeleted(try await f.prune()) == [id])
        #expect(f.store.snapshot().containers.isEmpty)
        #expect(waiter.removal.finished)
        #expect(waiter.removal.code == (replacementRun ? nil : 0))
        await f.gateway.finishPruneTestEvents(retrySubscription)
        let events = await pruneEvents(retryStream)
        #expect(events.map { $0["Action"].string } == ["destroy", "prune"])
        #expect(events.map { $0["Actor"]["ID"].string } == [id, ""])
    }
}

@Test func containerPruneMissingNativeWithoutRemovalEvidenceKeepsStatusUnknown() async throws {
    try await withPruneFixture { f in
        let id = try await f.create("prune-unknown-removal")
        try await f.runtime.delete(try f.store.container(id).runtimeName, force: false)
        let waiter = await f.gateway.pruneTestWaiter(id)
        #expect(try pruneDeleted(try await f.prune()) == [id])
        #expect(waiter.removal.finished)
        #expect(waiter.removal.code == nil)
    }
}

@Test func containerPruneRemovalResultIsClearedForNewObservationAndCommit() {
    let observations = ExitObservations()
    let waiter = observations.wait(container: "container")
    observations.setPendingRemovalCode(container: "container", code: 0)
    #expect(observations.pendingRemovalCode(container: "container") == 0)
    #expect(!waiter.removal.finished)
    observations.started(container: "container", runID: "new-run")
    #expect(observations.pendingRemovalCode(container: "container") == nil)
    observations.setPendingRemovalCode(container: "container", code: 17)
    observations.retire(container: "container", exitCode: 17)
    #expect(observations.pendingRemovalCode(container: "container") == nil)
    #expect(waiter.removal.finished && waiter.removal.code == 17)
}

@Test func containerPruneDefersAnActiveObserverThenPreservesItsExitCode() async throws {
    try await withPruneFixture { f in
        let id = try await f.create("prune-observed-exit")
        let process = ControlledProcess()
        await f.runtime.holdProcess(process)
        try #require(await f.gateway.handle(try Request(method: "POST", uri: "/containers/\(id)/start")).status == 204)
        await f.runtime.stop(try f.store.container(id).runtimeName, seconds: 0, signal: nil)
        #expect(try pruneDeleted(try await f.prune()).isEmpty)
        #expect(await f.runtime.deleteAttempts.isEmpty)
        await process.finish(17)
        try await eventually {
            let finished = await f.gateway.monitors[id] == nil
            let observed = try f.store.container(id).exitCode == 17
            return finished && observed
        }
        let waiter = await f.gateway.pruneTestWaiter(id)
        #expect(try pruneDeleted(try await f.prune()) == [id])
        #expect(waiter.removal.finished)
        #expect(waiter.removal.code == 17)
    }
}

@Test func containerPruneCancellationDoesNotBeginAnotherDeletion() async throws {
    try await withPruneFixture { f in
        var ids: [String] = []
        for index in 0..<3 { ids.append(try await f.create("prune-cancel-\(index)")) }
        ids.sort()
        let firstName = try f.store.container(ids[0]).runtimeName
        await f.runtime.pauseDeletion(firstName)
        let task = Task { try await f.prune() }
        do {
            try await eventually { await f.runtime.deletionPending }
            task.cancel()
            // Model a native delete that ignores cancellation until its effect
            // completes. That first removal must finish, but no next one starts.
            await f.runtime.releaseDeletion()
            let response = try await task.value
            #expect(response.status != 200)
            #expect(Set(f.store.snapshot().containers.keys) == Set(ids.dropFirst()))
            #expect(await f.runtime.deleteAttempts == [firstName])
            #expect(await f.gateway.eventHistory.events.filter { $0["Action"] == "prune" }.isEmpty)
            #expect(await f.runtime.forcedDeletes.isEmpty)
        } catch {
            task.cancel()
            await f.runtime.releaseDeletion()
            _ = try? await task.value
            throw error
        }
    }
}

@Test func containerPruneCompletesRemovedWaiterAndCleansPendingExecAndScheduler() async throws {
    try await withPruneFixture { f in
        let id = try await f.create("prune-cleanup", labels: ["purpose": "prune-test"])
        // Create a real pending exec against a running native snapshot, then
        // quiesce it without introducing an exit observer or a guest process.
        try await f.nativeState(id, "running")
        let execution = await f.gateway.handle(
            try Request(
                method: "POST", uri: "/containers/\(id)/exec", body: JSON.object(["Cmd": ["true"]]).data()))
        try #require(execution.status == 201)
        let execID = try JSON.decode(execution.body)["Id"].string
        try await f.nativeState(id, "stopped")
        let waiter = await f.gateway.pruneTestWaiter(id)
        await f.gateway.pruneTestSchedule(id)
        let (subscription, stream) = await f.gateway.pruneTestEvents()
        #expect(!waiter.removal.finished)
        #expect(try pruneDeleted(try await f.prune()) == [id])
        #expect(waiter.removal.finished)
        #expect(waiter.removal.code == 0)
        #expect(await f.gateway.execs[execID] == nil)
        #expect(await f.gateway.execTasks[execID] == nil)
        #expect(await f.gateway.restartDeadlines[id] == nil)
        #expect(await f.gateway.restartBackoff[id] == nil)
        let inspect = await f.gateway.handle(try Request(method: "GET", uri: "/exec/\(execID)/json"))
        #expect(inspect.status == 404)
        await f.gateway.finishPruneTestEvents(subscription)
        let events = await pruneEvents(stream)
        try #require(events.count == 2)
        #expect(events[1]["Action"] == "prune" && events[1]["Actor"] == ["ID": "", "Attributes": ["reclaimed": "0"]])
        #expect(events[0]["Type"].string == "container")
        #expect(events[0]["Action"].string == "destroy")
        #expect(events[0]["Actor"]["ID"].string == id)
        #expect(events[0]["Actor"]["Attributes"]["name"].string == "prune-cleanup")
        #expect(events[0]["Actor"]["Attributes"]["purpose"].string == "prune-test")
        #expect(await f.runtime.startCount == 0)
    }
}

import Foundation
import Testing

@testable import DockAirCore

private struct UpdateFixture: Sendable {
    let directory: String
    let store: Store
    let runtime: FixtureRuntime
    let gateway: Gateway

    func create(_ name: String = "update-target", policy: String = "no", autoRemove: Bool = false) async throws
        -> String
    {
        let response = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=" + name,
                body: JSON.object([
                    "Image": "alpine:3.22", "Labels": ["purpose": "update-test"],
                    "HostConfig": [
                        "Memory": 268_435_456, "AutoRemove": .bool(autoRemove),
                        "RestartPolicy": ["Name": .string(policy), "MaximumRetryCount": 0],
                    ],
                ]).data()))
        try #require(response.status == 201)
        return try JSON.decode(response.body)["Id"].string
    }

    func update(_ ref: String, _ body: JSON, version: String = "") async throws -> Response {
        await gateway.handle(
            try Request(method: "POST", uri: version + "/containers/\(ref)/update", body: body.data()))
    }

    func start(_ id: String) async throws -> ControlledProcess {
        let process = ControlledProcess()
        await runtime.holdProcess(process)
        try #require(await gateway.handle(try Request(method: "POST", uri: "/containers/\(id)/start")).status == 204)
        return process
    }

    func exit(_ id: String, process: ControlledProcess, code: Int32) async throws {
        await runtime.stop(try store.container(id).runtimeName, seconds: 0, signal: nil)
        await process.finish(code)
        try await eventually {
            let observed = try store.container(id).exitCode == code
            let finished = await gateway.monitors[id] == nil
            return observed && finished
        }
    }

    func persisted(_ id: String) throws -> ContainerRecord {
        let snapshot = try JSONDecoder().decode(
            Snapshot.self, from: Data(contentsOf: URL(fileURLWithPath: directory + "/state.json")))
        return try #require(snapshot.containers[id])
    }
}

private func withUpdateFixture(
    reconcile: Bool = true, _ body: (UpdateFixture) async throws -> Void
) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    do {
        if reconcile { await gateway.reconcile() }
        try await body(UpdateFixture(directory: directory, store: store, runtime: runtime, gateway: gateway))
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

private func updatePolicy(_ name: String, retries: Int64 = 0) -> JSON {
    ["RestartPolicy": ["Name": .string(name), "MaximumRetryCount": .integer(retries)]]
}

extension Gateway {
    fileprivate func updateTestSchedule(_ id: String, deadline: Date, backoff: TimeInterval = 8) {
        restartDeadlines[id] = deadline
        restartBackoff[id] = backoff
    }

    fileprivate func updateTestEvents() -> (String, AsyncStream<JSON>) {
        let id = newID()
        let (events, continuation) = AsyncStream<JSON>.makeStream(bufferingPolicy: .bufferingOldest(32))
        subscribers[id] = EventSubscriber(include: { _ in true }, continuation: continuation)
        return (id, events)
    }

    fileprivate func finishUpdateTestEvents(_ id: String) { subscribers.removeValue(forKey: id)?.continuation.finish() }
}

private func updateEvents(_ stream: AsyncStream<JSON>) async -> [JSON] {
    var events: [JSON] = []
    for await event in stream { events.append(event) }
    return events
}

@Test(arguments: ["no", "always", "unless-stopped", "on-failure"])
func containerUpdatePersistsPolicyAndPreservesRunningIdentity(name: String) async throws {
    try await withUpdateFixture { f in
        let id = try await f.create()
        _ = try await f.start(id)
        let before = try f.store.container(id)
        let native = try await f.runtime.container(before.runtimeName)
        let body = updatePolicy(name, retries: name == "on-failure" ? 3 : 0)
        for ref in [id, String(id.prefix(12)), before.name] {
            let response = try await f.update(ref, body, version: "/v1.45")
            #expect(response.status == 200)
            #expect(try JSON.decode(response.body) == JSON.object(["Warnings": []]))
        }
        var expected = before
        expected.config["HostConfig"]["RestartPolicy"] = body["RestartPolicy"]
        #expect(try JSON.encode(f.store.container(id)) == JSON.encode(expected))
        #expect(try JSON.encode(f.persisted(id)) == JSON.encode(expected))
        #expect(try await f.runtime.container(before.runtimeName) == native)
        #expect(await f.runtime.startCount == 1)
        let inspected = await f.gateway.handle(try Request(method: "GET", uri: "/containers/\(id)/json"))
        #expect(try JSON.decode(inspected.body)["HostConfig"]["RestartPolicy"] == body["RestartPolicy"])
    }
}

@Test(arguments: [
    JSON.object([:]), JSON.object(["RestartPolicy": .null]), JSON.object(["RestartPolicy": [:]]),
    JSON.object(["RestartPolicy": ["Name": ""]]),
    JSON.object([
        "RestartPolicy": ["Name": .null, "MaximumRetryCount": 0], "CpuShares": 0, "CpusetCpus": "",
        "PidsLimit": .null, "MemorySwappiness": .null, "OomKillDisable": .null,
    ]),
])
func containerUpdateEmptyPolicyIsNoop(body: JSON) async throws {
    try await withUpdateFixture { f in
        let id = try await f.create(policy: "always")
        let before = try f.store.container(id)
        #expect((try await f.update(id, body)).status == 200)
        #expect(try JSON.encode(f.store.container(id)) == JSON.encode(before))
        await f.gateway.reconcile()
        #expect(await f.runtime.startCount == 0)
        #expect((try await f.update(id, ["RestartPolicy": ["Name": "on-failure"]])).status == 200)
        #expect(
            try f.store.container(id).config["HostConfig"]["RestartPolicy"]
                == updatePolicy("on-failure")["RestartPolicy"])
    }
}

@Test(arguments: [
    (JSON.object(["RestartPolicy": false]), 400), (JSON.object(["RestartPolicy": []]), 400),
    (JSON.object(["RestartPolicy": ["Name": 1]]), 400),
    (JSON.object(["RestartPolicy": ["Name": "invalid"]]), 400),
    (JSON.object(["RestartPolicy": ["Name": "always", "MaximumRetryCount": 1]]), 400),
    (JSON.object(["RestartPolicy": ["Name": "on-failure", "MaximumRetryCount": -1]]), 400),
    (JSON.object(["RestartPolicy": ["Name": "on-failure", "MaximumRetryCount": "1"]]), 400),
    (JSON.object(["RestartPolicy": ["Name": "on-failure", "MaximumRetryCount": .number(1.5)]]), 400),
    (JSON.object(["RestartPolicy": ["Name": "on-failure", "MaximumRetryCount": 2_147_483_648]]), 400),
    (JSON.object(["RestartPolicy": ["Name": "always", "Unknown": true]]), 501),
    (JSON.object(["Memory": 1, "RestartPolicy": ["Name": "always"]]), 501),
    (JSON.object(["PidsLimit": 0, "RestartPolicy": ["Name": "always"]]), 501),
    (JSON.object(["MemorySwappiness": 0, "RestartPolicy": ["Name": "always"]]), 501),
    (JSON.object(["OomKillDisable": false, "RestartPolicy": ["Name": "always"]]), 501),
])
func containerUpdateRejectsInvalidAndUnsupportedFields(body: JSON, status: Int) async throws {
    try await withUpdateFixture { f in
        let id = try await f.create()
        let before = try f.store.container(id)
        #expect((try await f.update(id, body)).status == status)
        #expect(try JSON.encode(f.store.container(id)) == JSON.encode(before))
        #expect(await f.runtime.startCount == 0)
    }
}

@Test func containerUpdateRejectsMalformedBodyAndQuery() async throws {
    try await withUpdateFixture { f in
        let id = try await f.create()
        for (text, query) in [("", ""), ("{", ""), ("null", ""), ("[]", ""), ("{}", "?unknown=1")] {
            let response = await f.gateway.handle(
                try Request(method: "POST", uri: "/containers/\(id)/update" + query, body: Data(text.utf8)))
            #expect(response.status == 400)
        }
        #expect(try f.store.container(id).config["HostConfig"]["RestartPolicy"]["Name"].string == "no")
    }
}

@Test func containerUpdateRequiresOwnedNativeResource() async throws {
    try await withUpdateFixture { f in
        #expect((try await f.update("unknown", updatePolicy("always"))).status == 404)
        let id = try await f.create()
        let before = try f.store.container(id)
        var native = try await f.runtime.container(before.runtimeName)
        native["configuration"]["labels"]["io.dockair.id"] = "foreign"
        await f.runtime.replaceSnapshot(before.runtimeName, with: native)
        #expect((try await f.update(id, updatePolicy("always"))).status == 409)
        #expect((try await f.update(id, [:])).status == 409)
        try await f.runtime.delete(before.runtimeName, force: true)
        #expect((try await f.update(id, updatePolicy("always"))).status == 409)
        #expect(try JSON.encode(f.store.container(id)) == JSON.encode(before))
    }
}

@Test func containerUpdateAutoRemoveRetainsItsConstraints() async throws {
    try await withUpdateFixture { f in
        let id = try await f.create(autoRemove: true)
        for policy in ["always", "unless-stopped", "on-failure"] {
            #expect((try await f.update(id, updatePolicy(policy))).status == 409)
        }
        for body in [JSON.object([:]), updatePolicy("no")] {
            #expect((try await f.update(id, body)).status == 200)
        }
        #expect(try f.store.container(id).config["HostConfig"]["AutoRemove"].bool)
        #expect(await f.runtime.startCount == 0)
    }
}

@Test func containerUpdateEmitsSuccessfulEventOnly() async throws {
    try await withUpdateFixture { f in
        let id = try await f.create()
        let (subscription, stream) = await f.gateway.updateTestEvents()
        #expect((try await f.update(id, updatePolicy("always"))).status == 200)
        #expect((try await f.update(id, ["Memory": 1])).status == 501)
        await f.gateway.finishUpdateTestEvents(subscription)
        let events = await updateEvents(stream)
        try #require(events.count == 1)
        #expect(events[0]["Type"].string == "container" && events[0]["Action"].string == "update")
        #expect(events[0]["Actor"]["ID"].string == id)
        #expect(events[0]["Actor"]["Attributes"]["name"].string == "update-target")
        #expect(events[0]["Actor"]["Attributes"]["image"].string == "alpine:3.22")
        #expect(events[0]["Actor"]["Attributes"]["purpose"].string == "update-test")
        #expect(try f.persisted(id).config["HostConfig"]["RestartPolicy"]["Name"].string == "always")
    }
}

@Test func containerUpdateFailedSavePreservesSchedulerAndEmitsNothing() async throws {
    try await withUpdateFixture { f in
        let id = try await f.create(policy: "always")
        let process = try await f.start(id)
        try await f.exit(id, process: process, code: 7)
        let deadline = Date.distantFuture
        await f.gateway.updateTestSchedule(id, deadline: deadline)
        let before = try f.store.container(id)
        try #require(before.restartPending)
        let startup = await f.gateway.startupSupervision
        let (subscription, stream) = await f.gateway.updateTestEvents()
        let path = f.directory + "/state.json"
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        #expect((try await f.update(id, updatePolicy("no"))).status == 500)
        #expect(try JSON.encode(f.store.container(id)) == JSON.encode(before))
        #expect(await f.gateway.restartDeadlines[id] == deadline)
        #expect(await f.gateway.restartBackoff[id] == 8)
        #expect(await f.gateway.startupSupervision == startup)
        await f.gateway.finishUpdateTestEvents(subscription)
        #expect(await updateEvents(stream).isEmpty)
    }
}

@Test(arguments: [
    ("no", Int64(0), Int32(7), 0, false), ("on-failure", 0, 0, 0, false),
    ("on-failure", 2, 7, 2, false), ("on-failure", 0, 7, 0, true),
])
func containerUpdateCancelsOnlyIneligiblePendingRetry(
    policy: String, retries: Int64, code: Int32, count: Int, unknownExit: Bool
) async throws {
    try await withUpdateFixture { f in
        let id = try await f.create(policy: "always")
        let process = try await f.start(id)
        try await f.exit(id, process: process, code: code)
        try f.store.update {
            $0.containers[id]?.restartCount = count
            if unknownExit { $0.containers[id]?.exitCode = nil }
        }
        try #require(try f.store.container(id).restartPending)
        await f.gateway.updateTestSchedule(id, deadline: .distantFuture)
        #expect((try await f.update(id, updatePolicy(policy, retries: retries))).status == 200)
        #expect(try !f.store.container(id).restartPending)
        #expect(await f.gateway.restartDeadlines[id] == nil)
        #expect(await f.gateway.restartBackoff[id] == 8)
        #expect(try f.store.container(id).restartCount == count)
        if unknownExit { #expect(try f.store.container(id).exitCode == nil) }
        await f.gateway.reconcile()
        #expect(await f.runtime.startCount == 1)
    }
}

@Test func containerUpdateDisablingRetryReleasesAnExistingWaiter() async throws {
    try await withUpdateFixture { f in
        let id = try await f.create(policy: "always")
        let process = try await f.start(id)
        try await f.exit(id, process: process, code: 7)
        await f.gateway.updateTestSchedule(id, deadline: .distantFuture)
        let server = try await GatewayServer.start(gateway: f.gateway, socket: f.directory + "/wait.sock")
        let headers = f.directory + "/wait.headers"
        let waiter = Task {
            try await ProcessRunner(binary: "/usr/bin/curl").run(
                [
                    "--silent", "--show-error", "--no-buffer", "--max-time", "3", "--dump-header", headers,
                    "--unix-socket", server.socket, "--request", "POST", "http://localhost/containers/\(id)/wait",
                ], timeout: .seconds(4))
        }
        do {
            // HTTP headers prove the pending streaming wait was registered, not
            // a later immediate wait against the already-updated container.
            try await eventually {
                (try? String(contentsOfFile: headers, encoding: .utf8))?.contains("200 OK") == true
            }
            #expect((try await f.update(id, updatePolicy("no"))).status == 200)
            let result = try await waiter.value
            #expect(result.code == 0)
            #expect(try JSON.decode(result.stdout)["StatusCode"].int == 7)
            #expect(await f.runtime.startCount == 1)
            await server.stop()
        } catch {
            waiter.cancel()
            _ = try? await waiter.value
            await server.stop()
            throw error
        }
    }
}

@Test func containerUpdateEligibleRetryPreservesDeadlineBackoffAndCount() async throws {
    try await withUpdateFixture { f in
        let id = try await f.create(policy: "always")
        let process = try await f.start(id)
        try await f.exit(id, process: process, code: 7)
        try f.store.update { $0.containers[id]?.restartCount = 1 }
        let deadline = Date.distantFuture
        await f.gateway.updateTestSchedule(id, deadline: deadline, backoff: 16)
        #expect((try await f.update(id, updatePolicy("on-failure", retries: 3))).status == 200)
        #expect(try f.store.container(id).restartPending)
        #expect(try f.store.container(id).restartCount == 1)
        #expect(await f.gateway.restartDeadlines[id] == deadline)
        #expect(await f.gateway.restartBackoff[id] == 16)
        await f.runtime.holdProcess(ControlledProcess())
        await f.gateway.updateTestSchedule(id, deadline: .distantPast, backoff: 16)
        await f.gateway.reconcile()
        #expect(await f.runtime.startCount == 2)
        #expect(try f.store.container(id).restartCount == 2)
    }
}

@Test func containerUpdateGovernsLaterExitsAndRetryLimit() async throws {
    try await withUpdateFixture { f in
        let id = try await f.create()
        let first = try await f.start(id)
        #expect((try await f.update(id, updatePolicy("on-failure", retries: 1))).status == 200)
        try await f.exit(id, process: first, code: 7)
        #expect(try f.store.container(id).restartPending)
        let second = ControlledProcess()
        await f.runtime.holdProcess(second)
        await f.gateway.updateTestSchedule(id, deadline: .distantPast)
        await f.gateway.reconcile()
        #expect(await f.runtime.startCount == 2)
        try await f.exit(id, process: second, code: 7)
        #expect(try f.store.container(id).restartCount == 1)
        #expect(try !f.store.container(id).restartPending)
        await f.gateway.reconcile()
        #expect(await f.runtime.startCount == 2)
    }
}

@Test(arguments: [false, true])
func containerUpdateDoesNotRearmStoppedOrSuppressedRuns(manuallyStopped: Bool) async throws {
    try await withUpdateFixture { f in
        let id = try await f.create()
        let process = try await f.start(id)
        try await f.exit(id, process: process, code: 7)
        try f.store.update {
            $0.containers[id]?.manuallyStopped = manuallyStopped
            $0.containers[id]?.restartCount = 3
        }
        let before = try f.store.container(id)
        #expect((try await f.update(id, updatePolicy("always"))).status == 200)
        var expected = before
        expected.config["HostConfig"]["RestartPolicy"] = updatePolicy("always")["RestartPolicy"]
        #expect(try JSON.encode(f.store.container(id)) == JSON.encode(expected))
        await f.gateway.reconcile()
        #expect(await f.runtime.startCount == 1)
    }
}

@Test func containerUpdateBeforeFirstReconcileDoesNotConsumeOtherStartupPolicies() async throws {
    try await withUpdateFixture(reconcile: false) { f in
        let updated = try await f.create("updated", policy: "no")
        let untouched = try await f.create("untouched", policy: "always")
        for id in [updated, untouched] {
            let process = try await f.start(id)
            #expect(await f.gateway.handle(try Request(method: "POST", uri: "/containers/\(id)/stop")).status == 204)
            try await f.exit(id, process: process, code: 0)
        }
        #expect((try await f.update(updated, updatePolicy("always"))).status == 200)
        await f.gateway.reconcile()
        #expect(try f.store.container(updated).manuallyStopped)
        #expect(try !f.store.container(updated).restartPending)
        #expect(try f.store.container(untouched).restartPending)
        await f.runtime.holdProcess(ControlledProcess())
        await f.gateway.updateTestSchedule(untouched, deadline: .distantPast)
        await f.gateway.reconcile()
        #expect(await f.runtime.startCount == 3)
        #expect(try await f.runtime.container("updated")["status"]["state"].string == "stopped")
    }
}

@Test(arguments: ["always", "unless-stopped"])
func containerUpdateFreshGatewayRecoversPersistedPolicy(policy: String) async throws {
    try await withUpdateFixture { f in
        let id = try await f.create()
        let process = try await f.start(id)
        #expect(await f.gateway.handle(try Request(method: "POST", uri: "/containers/\(id)/stop")).status == 204)
        try await f.exit(id, process: process, code: 0)
        #expect((try await f.update(id, updatePolicy(policy))).status == 200)
        await f.gateway.closeStreams()
        // Reopen a copy of the durable snapshot under its own store lock. The
        // old Gateway/Store remain retained by this fixture until it returns.
        let restoredDirectory = f.directory + "/restored"
        try privateDirectory(restoredDirectory)
        try FileManager.default.copyItem(atPath: f.directory + "/state.json", toPath: restoredDirectory + "/state.json")
        let restored = try Store(directory: restoredDirectory)
        let recovered = Gateway(store: restored, runtime: f.runtime)
        do {
            await f.runtime.holdProcess(ControlledProcess())
            await recovered.reconcile()
            await recovered.updateTestSchedule(id, deadline: .distantPast)
            await recovered.reconcile()
            #expect(await f.runtime.startCount == (policy == "always" ? 2 : 1))
            #expect(try restored.container(id).config["HostConfig"]["RestartPolicy"]["Name"].string == policy)
            #expect(try restored.container(id).manuallyStopped == (policy == "unless-stopped"))
            await recovered.closeStreams()
        } catch {
            await recovered.closeStreams()
            throw error
        }
    }
}

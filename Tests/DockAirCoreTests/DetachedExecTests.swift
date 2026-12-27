import Foundation
import Synchronization
import Testing

@testable import DockAirCore

private struct DetachedExecFixture: Sendable {
    let runtime: FixtureRuntime
    let gateway: Gateway

    func createExec(command: String = "true", stdin: Bool = false, tty: Bool = false) async throws -> String {
        let response = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/detached/exec",
                body: JSON.object([
                    "Cmd": [.string(command)], "AttachStdout": true, "AttachStderr": true,
                    "AttachStdin": .bool(stdin), "Tty": .bool(tty),
                    "ConsoleSize": tty ? [20, 60] : .null,
                ]).data()))
        try #require(response.status == 201)
        return try JSON.decode(response.body)["Id"].string
    }

    func startRequest(_ id: String, tty: Bool = false, size: JSON = .null) throws -> Request {
        try Request(
            method: "POST", uri: "/exec/\(id)/start",
            body: JSON.object(["Detach": true, "Tty": .bool(tty), "ConsoleSize": size]).data())
    }

    func events(for id: String) async -> [JSON] {
        await gateway.eventHistory.events.filter { $0["Actor"]["Attributes"]["execID"].string == id }
    }

    func inspect(_ id: String) async throws -> JSON {
        let response = await gateway.handle(try Request(method: "GET", uri: "/exec/\(id)/json"))
        try #require(response.status == 200)
        return try JSON.decode(response.body)
    }
}

private func withDetachedExecFixture(labels: JSON = [:], _ body: (DetachedExecFixture) async throws -> Void)
    async throws
{
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    // Keep the container's init process alive independently of its execs.
    await runtime.holdProcess(ControlledProcess())
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    do {
        let created = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=detached",
                body: JSON.object(["Image": "alpine:3.22", "Labels": labels]).data()))
        try #require(created.status == 201)
        try #require(await gateway.handle(try Request(method: "POST", uri: "/containers/detached/start")).status == 204)
        try await body(DetachedExecFixture(runtime: runtime, gateway: gateway))
        await runtime.releaseExecStartup()
        await gateway.closeStreams()
    } catch {
        await runtime.releaseExecStartup()
        await gateway.closeStreams()
        throw error
    }
}

// Observe the same subscriber path as GET /events without needing a socket
// consumer or modifying production event handling.
extension Gateway {
    fileprivate func detachedExecTestEvents() -> AsyncStream<JSON> {
        let (events, continuation) = AsyncStream<JSON>.makeStream(bufferingPolicy: .bufferingOldest(16))
        subscribers[newID()] = EventSubscriber(include: { _ in true }, continuation: continuation)
        return events
    }
}

@Test func detachedExecFixtureCountsStartupBeforeNotifyingTheGateway() async throws {
    let runtime = FixtureRuntime()
    _ = try await runtime.execute(
        "detached", request: ["Cmd": ["true"]], stdin: nil,
        started: { _ in
            #expect(await runtime.startedExecutions == 1)
        },
        output: { _, _ in })
}

@Test func detachedExecWaitsForNativeStartupThenReturnsWhileRunning() async throws {
    try await withDetachedExecFixture { fixture in
        await fixture.runtime.probe(code: 23, delay: .seconds(2), startDelay: .milliseconds(20))
        await fixture.runtime.pauseExecStartup()
        let id = try await fixture.createExec()
        let returned = Mutex(false)
        let request = try fixture.startRequest(id)
        let starting = Task {
            let response = await fixture.gateway.handle(request)
            returned.withLock { $0 = true }
            return response
        }
        do {
            try await eventually { await fixture.runtime.execStartupPending }
            #expect(!returned.withLock { $0 })
            #expect(await fixture.runtime.startedExecutions == 0)
            await fixture.runtime.releaseExecStartup()
            let response = await starting.value
            #expect(response.status == 200)
            #expect(response.upgrade == nil && response.stream == nil)
            #expect(response.body.isEmpty && response.headers["Upgrade"] == nil)
            #expect(await fixture.runtime.startedExecutions == 1)
            #expect(await fixture.gateway.execTasks.count == 1)
            let state = try await fixture.inspect(id)
            #expect(state["Running"].bool)
            #expect(state["ExitCode"].int == -1)
            #expect(await fixture.gateway.execs[id]?.completed == false)
        } catch {
            starting.cancel()
            await fixture.runtime.releaseExecStartup()
            _ = await starting.value
            throw error
        }
    }
}

@Test(arguments: [Int32(0), Int32(23), Int32(137)])
func detachedExecRetainsExactExitStatusAndEvents(code: Int32) async throws {
    try await withDetachedExecFixture(labels: [
        "name": "not-the-name", "image": "not-the-image", "execID": "not-the-session", "exitCode": "not-an-exit",
        "team": "ci",
    ]) { fixture in
        await fixture.runtime.probe(code: code, delay: .milliseconds(50))
        let events = await fixture.gateway.detachedExecTestEvents()
        let captured = Mutex<[JSON]>([])
        let observing = Task {
            for await event in events { captured.withLock { $0.append(event) } }
        }
        defer { observing.cancel() }
        let id = try await fixture.createExec()
        let session = try #require(await fixture.gateway.execs[id])
        #expect(await fixture.gateway.handle(try fixture.startRequest(id)).status == 200)
        try await eventually { await fixture.gateway.execs[id]?.completed == true }
        let state = try await fixture.inspect(id)
        #expect(!state["Running"].bool)
        #expect(state["ExitCode"].int == Int64(code))
        #expect(await session.console.finished)
        try await eventually { await fixture.gateway.execTasks.isEmpty }
        try await eventually { captured.withLock { $0.last?["Action"] == "exec_die" } }
        let emitted = captured.withLock { $0 }
        #expect(emitted.map { $0["Action"].string } == ["exec_create", "exec_start", "exec_die"])
        #expect(emitted.allSatisfy { $0["Actor"]["ID"].string == session.containerID })
        for event in emitted {
            var expected: JSON = ["name": "detached", "image": "alpine:3.22", "execID": .string(id), "team": "ci"]
            if event["Action"] == "exec_die" { expected["exitCode"] = .string(String(code)) }
            #expect(event["Actor"]["Attributes"] == expected)
        }
    }
}

@Test func execLifecycleEventsCaptureTheNameAtEachTransition() async throws {
    try await withDetachedExecFixture { fixture in
        let rejected = await fixture.gateway.handle(
            try Request(method: "POST", uri: "/containers/detached/exec", body: JSON.object(["Cmd": []]).data()))
        #expect(rejected.status == 400)
        let id = try await fixture.createExec()
        let renamed = await fixture.gateway.handle(
            try Request(method: "POST", uri: "/containers/detached/rename?name=renamed"))
        try #require(renamed.status == 204)
        try #require(await fixture.gateway.handle(try fixture.startRequest(id)).status == 200)
        try await eventually { await fixture.gateway.execs[id]?.completed == true }
        let events = await fixture.gateway.eventHistory.events.filter { $0["Action"].string.hasPrefix("exec_") }
        #expect(events.map { $0["Action"].string } == ["exec_create", "exec_start", "exec_die"])
        #expect(events.map { $0["Actor"]["Attributes"]["name"].string } == ["detached", "renamed", "renamed"])
        #expect(events.allSatisfy { $0["Actor"]["Attributes"]["execID"].string == id })
    }
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func execLifecycleEventsDockerClient() async throws {
    try await withDetachedExecFixture { fixture in
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
        env["DOCKER_CONFIG"] = directory + "/config"
        try privateDirectory(directory + "/config")
        let docker = try ProcessRunner(binary: executablePath("docker"), environment: env)
        let server = try await GatewayServer.start(gateway: fixture.gateway, socket: directory + "/docker.sock")
        do {
            let host = ["--host", "unix://" + server.socket]
            for flags in [[], ["-d"]] {
                let result = try await docker.run(
                    host + ["exec"] + flags + [
                        "-e", "EVENT_MARKER=fixture-env-value", "detached", "true", "fixture-arg-value",
                    ], timeout: .seconds(15))
                try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
            }
            try await eventually { await fixture.gateway.execTasks.isEmpty }
            let result = try await docker.run(
                host + [
                    "events", "--since", "1", "--until", String(format: "%.6f", Date().timeIntervalSince1970),
                    "--filter", "container=detached", "--filter", "event=exec_create", "--filter", "event=exec_start",
                    "--filter", "event=exec_die", "--format", "{{json .}}",
                ], timeout: .seconds(15))
            try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
            let rows = try result.stdout.split(separator: 10).map { try JSON.decode(Data($0)) }
            let groups = Dictionary(grouping: rows) { $0["Actor"]["Attributes"]["execID"].string }
            try #require(groups.count == 2)
            for (id, events) in groups {
                let inspect = try await fixture.inspect(id)
                #expect(events.map { $0["Action"].string } == ["exec_create", "exec_start", "exec_die"])
                #expect(events.allSatisfy { $0["Actor"]["ID"] == inspect["ContainerID"] })
                #expect(events.last?["Actor"]["Attributes"]["exitCode"] == "0")
            }
            let wire = String(decoding: result.stdout, as: UTF8.self)
            #expect(!wire.contains("fixture-env-value") && !wire.contains("fixture-arg-value"))
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }
}

@Test func detachedExecDiscardsHeavyOutputWithoutConsumer() async throws {
    try await withDetachedExecFixture { fixture in
        // Existing fixture emits 8 MiB in 2048 writes; no HTTP output consumer
        // is ever installed. A single queued/acknowledged frame would stall it.
        let id = try await fixture.createExec(command: "fixture-burst")
        let response = await fixture.gateway.handle(try fixture.startRequest(id))
        #expect(response.status == 200)
        #expect(response.upgrade == nil && response.stream == nil && response.body.isEmpty)
        try await eventually { await fixture.gateway.execs[id]?.completed == true }
        #expect(try await fixture.inspect(id)["ExitCode"].int == 0)
        try await eventually { await fixture.gateway.execTasks.isEmpty }
    }
}

@Test func detachedExecDiscardsBothOutputChannels() async throws {
    try await withDetachedExecFixture { fixture in
        await fixture.runtime.probe(
            code: 17, output: Data(repeating: 1, count: 1024 * 1024),
            stderr: Data(repeating: 2, count: 1024 * 1024))
        let id = try await fixture.createExec()
        let response = await fixture.gateway.handle(try fixture.startRequest(id))
        #expect(response.status == 200 && response.body.isEmpty)
        try await eventually { await fixture.gateway.execs[id]?.completed == true }
        #expect(try await fixture.inspect(id)["ExitCode"].int == 17)
        try await eventually { await fixture.gateway.execTasks.isEmpty }
    }
}

@Test func detachedExecMissingStartupNotificationFailsClosed() async throws {
    try await withDetachedExecFixture { fixture in
        let id = try await fixture.createExec(command: "fixture-no-start-notification")
        let response = await fixture.gateway.handle(try fixture.startRequest(id))
        #expect(response.status == 502 && response.upgrade == nil)
        #expect(try JSON.decode(response.body)["message"].string.contains("did not report exec startup"))
        #expect(await fixture.gateway.execTasks.isEmpty)
        #expect(await fixture.gateway.execs[id]?.completed == true)
        #expect(try await fixture.inspect(id)["Running"].bool == false)
    }
}

@Test func detachedExecStartupFailureReturnsHTTPErrorAndCannotRetry() async throws {
    try await withDetachedExecFixture { fixture in
        let id = try await fixture.createExec(command: "fixture-start-failure")
        let session = try #require(await fixture.gateway.execs[id])
        let response = await fixture.gateway.handle(try fixture.startRequest(id))
        #expect(response.status == 500)
        #expect(response.upgrade == nil && response.stream == nil)
        #expect(try JSON.decode(response.body)["message"].string.contains("fixture startup failed"))
        #expect(await fixture.gateway.execTasks.isEmpty)
        #expect(await session.console.finished)
        #expect(await fixture.gateway.execs[id]?.completed == true)
        let state = try await fixture.inspect(id)
        #expect(!state["Running"].bool && state["ExitCode"].int == 126)
        #expect(await fixture.gateway.handle(try fixture.startRequest(id)).status == 409)
        let events = await fixture.gateway.eventHistory.events.filter {
            $0["Actor"]["Attributes"]["execID"].string == id
        }
        #expect(events.map { $0["Action"].string } == ["exec_create", "exec_start", "exec_die"])
        #expect(events.last?["Actor"]["Attributes"]["exitCode"] == "126")
    }
}

@Test func attachedExecStartupFailureStillDeliversDiagnostic() async throws {
    try await withDetachedExecFixture { fixture in
        let id = try await fixture.createExec(command: "fixture-start-failure")
        let response = await fixture.gateway.handle(
            try Request(method: "POST", uri: "/exec/\(id)/start", body: JSON.object([:]).data()))
        #expect(response.status == 101 && response.upgrade != nil)
        let session = try #require(await fixture.gateway.execs[id])
        let output = ExecOutput(discardOnClose: false)
        // This returns on startup failure before its diagnostic is delivered;
        // otherwise the upgrade consumer could never start draining the frame.
        try await fixture.gateway.beginExec(session, output: output)
        var frames = output.stream.makeAsyncIterator()
        let diagnostic = try #require(try await frames.next())
        #expect(diagnostic.stream == 1)
        #expect(String(decoding: diagnostic.data, as: UTF8.self).contains("fixture startup failed"))
        await output.delivered(diagnostic.delivery)
        #expect(try await frames.next() == nil)
        #expect(try await fixture.inspect(id)["ExitCode"].int == 126)
        try await eventually { await fixture.gateway.execTasks.isEmpty }
    }
}

@Test func detachedExecRejectsDuplicateStart() async throws {
    try await withDetachedExecFixture { fixture in
        await fixture.runtime.probe(code: 0, delay: .seconds(2))
        let id = try await fixture.createExec()
        #expect(await fixture.gateway.handle(try fixture.startRequest(id)).status == 200)
        #expect(await fixture.gateway.handle(try fixture.startRequest(id)).status == 409)
        // Starting through the attached transport is also a duplicate.
        #expect(
            await fixture.gateway.handle(
                try Request(method: "POST", uri: "/exec/\(id)/start", body: JSON.object([:]).data())
            ).status == 409)
        #expect(await fixture.runtime.executionCount == 1)
        #expect(await fixture.runtime.startedExecutions == 1)
    }
}

@Test(arguments: [false, true])
func detachedExecRejectsOpenStdinWithoutConsumingSession(tty: Bool) async throws {
    try await withDetachedExecFixture { fixture in
        let id = try await fixture.createExec(stdin: true, tty: tty)
        let response = await fixture.gateway.handle(try fixture.startRequest(id, tty: tty))
        #expect(response.status == 501)
        #expect(try JSON.decode(response.body)["message"].string.contains("AttachStdin"))
        #expect(await fixture.gateway.execs[id]?.started == false)
        #expect(await fixture.runtime.executionCount == 0)
        #expect(await fixture.gateway.execTasks.isEmpty)
        let emitted = await fixture.gateway.eventHistory.events.filter { $0["Action"].string.hasPrefix("exec_") }
        #expect(emitted.map { $0["Action"].string } == ["exec_create"])
        #expect(emitted.first?["Actor"]["Attributes"]["execID"].string == id)
        // An attached start remains available, including its stdin transport.
        let attached = await fixture.gateway.handle(
            try Request(
                method: "POST", uri: "/exec/\(id)/start",
                body: JSON.object(["Tty": .bool(tty)]).data()))
        #expect(attached.status == 101 && attached.upgrade != nil)
    }
}

@Test(arguments: [false, true]) func detachedExecSupportsTTYAndResizeWithoutStdin(startTTY: Bool) async throws {
    try await withDetachedExecFixture { fixture in
        let process = ControlledProcess()
        await fixture.runtime.useExecProcess(process)
        await fixture.runtime.probe(code: 0, delay: .seconds(2))
        let id = try await fixture.createExec(tty: true)
        let response = await fixture.gateway.handle(try fixture.startRequest(id, tty: startTTY, size: [32, 100]))
        #expect(response.status == 200 && response.upgrade == nil && response.stream == nil)
        let state = try await fixture.inspect(id)
        #expect(state["Running"].bool && state["ProcessConfig"]["tty"].bool)
        let session = try #require(await fixture.gateway.execs[id])
        #expect(await session.console.started)
        #expect(
            await fixture.gateway.handle(try Request(method: "POST", uri: "/exec/\(id)/resize?h=40&w=120")).status
                == 200)
        #expect(await process.sizes == [startTTY ? [32, 100] : [20, 60], [40, 120]])
    }
}

@Test(arguments: ["ownership", "stopped", "removed", "shutdown"])
func detachedExecRevalidatesContainerBeforeLaunching(change: String) async throws {
    try await withDetachedExecFixture { fixture in
        let id = try await fixture.createExec()
        let expected: Int
        switch change {
        case "ownership":
            var replaced = try await fixture.runtime.container("detached")
            replaced["configuration"] = ["labels": ["io.dockair.id": "replacement"]]
            await fixture.runtime.replaceSnapshot("detached", with: replaced)
            expected = 409
        case "stopped":
            await fixture.runtime.stop("detached", seconds: 0, signal: nil)
            expected = 409
        case "removed":
            #expect(
                await fixture.gateway.handle(try Request(method: "DELETE", uri: "/containers/detached?force=1")).status
                    == 204)
            expected = 404
        default:
            await fixture.gateway.closeStreams()
            expected = 503
        }
        #expect(await fixture.gateway.handle(try fixture.startRequest(id)).status == expected)
        #expect(await fixture.events(for: id).map { $0["Action"].string } == ["exec_create"])
        #expect(await fixture.runtime.executionCount == 0)
        #expect(await fixture.gateway.execTasks.isEmpty)
    }
}

@Test func detachedExecRemovalCancelsAndDrainsRunningTask() async throws {
    try await withDetachedExecFixture { fixture in
        await fixture.runtime.probe(code: 0, delay: .seconds(2))
        let id = try await fixture.createExec()
        let session = try #require(await fixture.gateway.execs[id])
        #expect(await fixture.gateway.handle(try fixture.startRequest(id)).status == 200)
        #expect(
            await fixture.gateway.handle(try Request(method: "DELETE", uri: "/containers/detached?force=1")).status
                == 204)
        #expect(await fixture.runtime.cancelledExecutions == 1)
        #expect(await fixture.gateway.execTasks.isEmpty)
        #expect(await fixture.gateway.execs.isEmpty)
        #expect(await session.console.finished)
        #expect(await fixture.gateway.handle(try fixture.startRequest(id)).status == 404)
        #expect(await fixture.events(for: id).map { $0["Action"].string } == ["exec_create", "exec_start"])
    }
}

@Test func detachedExecShutdownCancelsAndDrainsRunningTask() async throws {
    try await withDetachedExecFixture { fixture in
        await fixture.runtime.probe(code: 0, delay: .seconds(2))
        let id = try await fixture.createExec()
        let session = try #require(await fixture.gateway.execs[id])
        #expect(await fixture.gateway.handle(try fixture.startRequest(id)).status == 200)
        await fixture.gateway.closeStreams()
        #expect(await fixture.runtime.cancelledExecutions == 1)
        #expect(await fixture.gateway.execTasks.isEmpty)
        #expect(await session.console.finished)
        #expect(await fixture.gateway.execs[id]?.completed == true)
        #expect(await fixture.gateway.execs[id]?.exitCode == 125)
        #expect(await fixture.events(for: id).last?["Actor"]["Attributes"]["exitCode"] == "125")
    }
}

@Test func detachedExecCancelledStartupDrainsBeforeRemoval() async throws {
    try await withDetachedExecFixture { fixture in
        await fixture.runtime.pauseExecStartup()
        let id = try await fixture.createExec()
        let session = try #require(await fixture.gateway.execs[id])
        let request = try fixture.startRequest(id)
        let starting = Task { await fixture.gateway.handle(request) }
        do {
            try await eventually { await fixture.runtime.execStartupPending }
            starting.cancel()
            let deletingEntered = Mutex(false)
            let deleting = Task {
                deletingEntered.withLock { $0 = true }
                return await fixture.gateway.handle(try Request(method: "DELETE", uri: "/containers/detached?force=1"))
            }
            try await eventually { deletingEntered.withLock { $0 } }
            // The fixture ignores cancellation while held. The startup owner
            // retains the mutation gate until native cooperation resumes.
            #expect(await fixture.runtime.records["detached"] != nil)
            await fixture.runtime.releaseExecStartup()
            #expect(await starting.value.status >= 400)
            #expect(try await deleting.value.status == 204)
            #expect(await fixture.runtime.cancelledExecutions == 1)
            #expect(await fixture.gateway.execTasks.isEmpty)
            #expect(await fixture.gateway.execs.isEmpty)
            #expect(await session.console.finished)
        } catch {
            starting.cancel()
            await fixture.runtime.releaseExecStartup()
            _ = await starting.value
            throw error
        }
    }
}

@Test func detachedExecShutdownDuringStartupNeverAcknowledgesSuccess() async throws {
    try await withDetachedExecFixture { fixture in
        await fixture.runtime.probe(code: 0, delay: .seconds(2))
        await fixture.runtime.pauseExecStartup()
        let id = try await fixture.createExec()
        let session = try #require(await fixture.gateway.execs[id])
        let request = try fixture.startRequest(id)
        let starting = Task { await fixture.gateway.handle(request) }
        do {
            try await eventually { await fixture.runtime.execStartupPending }
            let stopping = Task { await fixture.gateway.closeStreams() }
            try await eventually { await fixture.gateway.closing }
            // closeStreams cannot own the mutation gate until startup returns.
            await fixture.runtime.releaseExecStartup()
            #expect(await starting.value.status == 503)
            await stopping.value
            #expect(await fixture.runtime.cancelledExecutions == 1)
            #expect(await fixture.gateway.execTasks.isEmpty)
            #expect(await session.console.finished)
            #expect(await fixture.gateway.execs[id]?.completed == true)
        } catch {
            starting.cancel()
            await fixture.runtime.releaseExecStartup()
            _ = await starting.value
            throw error
        }
    }
}

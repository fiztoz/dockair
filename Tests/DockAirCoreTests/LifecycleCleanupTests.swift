import Foundation
import Synchronization
import Testing

@testable import DockAirCore

@Test func deletedContainersInvalidatePendingExecSessions() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    do {
        let name = "exec-reused-name"
        let create = try Request(
            method: "POST", uri: "/containers/create?name=" + name,
            body: JSON.object(["Image": "alpine:3.22"]).data())
        #expect(await gateway.handle(create).status == 201)
        #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/\(name)/start")).status == 204)
        let created = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/\(name)/exec",
                body: JSON.object(["Cmd": ["true"], "AttachStdin": true]).data()))
        let id = try JSON.decode(created.body)["Id"].string
        let session = try #require(await gateway.execs[id])
        let accepted = await gateway.handle(
            try Request(method: "POST", uri: "/exec/\(id)/start", body: JSON.object([:]).data()))
        #expect(accepted.upgrade != nil)
        #expect(await gateway.handle(try Request(method: "DELETE", uri: "/containers/\(name)?force=1")).status == 204)
        #expect(await gateway.execs.isEmpty)
        #expect(await session.console.finished)
        #expect(await gateway.handle(create).status == 201)
        #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/\(name)/start")).status == 204)
        #expect(
            await gateway.handle(
                try Request(method: "POST", uri: "/exec/\(id)/start", body: JSON.object([:]).data())
            ).status == 404)
        #expect(await runtime.executionCount == 0)
        // A previously accepted response can reach its upgrade after deletion.
        let (_, continuation) = AsyncThrowingStream<ExecFrame, any Error>.makeStream()
        await #expect(throws: APIError.self) { try await gateway.beginExec(session, continuation: continuation) }
        #expect(await runtime.executionCount == 0)
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

@Test func execUpgradeRechecksOwnershipAndDeletionDrainsExecution() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    do {
        #expect(
            await gateway.handle(
                try Request(
                    method: "POST", uri: "/containers/create?name=exec-upgrade",
                    body: JSON.object(["Image": "alpine:3.22"]).data())
            ).status == 201)
        #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/exec-upgrade/start")).status == 204)
        let created = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/exec-upgrade/exec",
                body: JSON.object(["Cmd": ["true"]]).data()))
        let id = try JSON.decode(created.body)["Id"].string
        let accepted = await gateway.handle(
            try Request(method: "POST", uri: "/exec/\(id)/start", body: JSON.object([:]).data()))
        #expect(accepted.upgrade != nil)
        let session = try #require(await gateway.execs[id])
        let original = try await runtime.container("exec-upgrade")
        var replaced = original
        replaced["configuration"] = ["labels": ["io.dockair.id": "replacement"]]
        await runtime.replaceSnapshot("exec-upgrade", with: replaced)
        let (_, continuation) = AsyncThrowingStream<ExecFrame, any Error>.makeStream()
        await #expect(throws: APIError.self) { try await gateway.beginExec(session, continuation: continuation) }
        #expect(await runtime.executionCount == 0)

        // Control: the same request executes when ownership still matches.
        await runtime.replaceSnapshot("exec-upgrade", with: original)
        await runtime.probe(code: 0, delay: .seconds(30))
        try await gateway.beginExec(session, continuation: continuation)
        #expect(await runtime.executionCount == 1)
        #expect(await gateway.execTasks.count == 1)
        #expect(
            await gateway.handle(try Request(method: "DELETE", uri: "/containers/exec-upgrade?force=1")).status == 204)
        #expect(await runtime.cancelledExecutions == 1)
        #expect(await gateway.execs.isEmpty)
        #expect(await gateway.execTasks.isEmpty)
        #expect(await session.console.finished)
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

@Test func execStartRejectsReplacedNativeOwnership() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    do {
        #expect(
            await gateway.handle(
                try Request(
                    method: "POST", uri: "/containers/create?name=exec-replaced",
                    body: JSON.object(["Image": "alpine:3.22"]).data())
            ).status == 201)
        #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/exec-replaced/start")).status == 204)
        let created = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/exec-replaced/exec",
                body: JSON.object(["Cmd": ["true"]]).data()))
        let id = try JSON.decode(created.body)["Id"].string
        var replaced = try await runtime.container("exec-replaced")
        replaced["configuration"] = ["labels": ["io.dockair.id": "replacement"]]
        await runtime.replaceSnapshot("exec-replaced", with: replaced)
        #expect(
            await gateway.handle(
                try Request(method: "POST", uri: "/exec/\(id)/start", body: JSON.object([:]).data())
            ).status == 409)
        #expect(await runtime.executionCount == 0)
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

@Test func exitObservationsReleaseSupersededRunsAndDeletedContainers() {
    let observations = ExitObservations()
    observations.started(container: "container", runID: "first")
    observations.finish("first", code: 7)
    #expect(observations.code("first") == 7)
    observations.started(container: "container", runID: "second")
    #expect(observations.code("first") == nil)
    observations.fail("second", message: "interrupted")
    observations.started(container: "container", runID: "third")
    #expect(observations.failure("second") == nil)
    observations.finish("third", code: 0)
    observations.retire(container: "container", exitCode: 0)
    #expect(observations.runID(container: "container") == nil)
    for run in ["first", "second", "third"] {
        #expect(observations.code(run) == nil)
        #expect(observations.failure(run) == nil)
    }
}

@Test func exitObservationsRetainOnlyRunsNeededByWaiters() throws {
    let observations = ExitObservations()
    observations.started(container: "container", runID: "first")
    var waiter: ExitObservations.Waiter? = observations.wait(container: "container")
    var secondWaiter: ExitObservations.Waiter? = observations.wait(container: "container")
    #expect(waiter?.runID == "first" && secondWaiter?.runID == "first")
    observations.finish("first", code: 23)
    for index in 0..<1000 {
        let run = "retry-\(index)"
        observations.started(container: "container", runID: run)
        observations.finish(run, code: 1)
        if index > 0 { #expect(observations.code("retry-\(index - 1)") == nil) }
    }
    #expect(waiter?.runID == "first")
    #expect(observations.code("first") == 23)
    waiter = nil
    #expect(observations.code("first") == 23)
    secondWaiter = nil
    #expect(observations.code("first") == nil)
    #expect(observations.code("retry-999") == 1)
    observations.retire(container: "container", exitCode: 0)
    #expect(observations.code("retry-999") == nil)
}

@Test func exitObservationsBindFutureWaitersToFirstStartAndAdvanceRetries() {
    let observations = ExitObservations()
    var waiter: ExitObservations.Waiter? = observations.wait(container: "container", nextRun: true)
    #expect(waiter?.runID == nil)
    observations.started(container: "container", runID: "first")
    observations.finish("first", code: 17)
    observations.started(container: "container", runID: "second")
    observations.finish("second", code: 0)
    #expect(waiter?.runID == "first")
    #expect(observations.code("first") == 17)
    waiter?.followCurrent()
    #expect(waiter?.runID == "second")
    #expect(observations.code("first") == nil)
    #expect(observations.code("second") == 0)
    observations.retire(container: "container", exitCode: 0)
    #expect(waiter?.runID == "second")
    #expect(observations.code("second") == 0)
    waiter = nil
    #expect(observations.code("second") == nil)
    // Late observer replies must not resurrect entries after deletion.
    observations.finish("first", code: 99)
    observations.fail("second", message: "late reply")
    #expect(observations.code("first") == nil)
    #expect(observations.failure("second") == nil)
}

@Test func cancelledExecStartupKeepsDeletionSerializedUntilNativeReturns() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    do {
        #expect(
            await gateway.handle(
                try Request(
                    method: "POST", uri: "/containers/create?name=exec-startup",
                    body: JSON.object(["Image": "alpine:3.22"]).data())
            ).status == 201)
        #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/exec-startup/start")).status == 204)
        let created = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/exec-startup/exec",
                body: JSON.object(["Cmd": ["true"]]).data()))
        let id = try JSON.decode(created.body)["Id"].string
        let accepted = await gateway.handle(
            try Request(method: "POST", uri: "/exec/\(id)/start", body: JSON.object([:]).data()))
        #expect(accepted.upgrade != nil)
        let session = try #require(await gateway.execs[id])
        let (_, continuation) = AsyncThrowingStream<ExecFrame, any Error>.makeStream()
        await runtime.pauseExecStartup()
        let starting = Task { try await gateway.beginExec(session, continuation: continuation) }
        do {
            try await eventually { await runtime.execStartupPending }
            starting.cancel()
            let deletionEntered = Mutex(false)
            let deleting = Task {
                deletionEntered.withLock { $0 = true }
                return await gateway.handle(try Request(method: "DELETE", uri: "/containers/exec-startup?force=1"))
            }
            try await eventually { deletionEntered.withLock { $0 } }
            // Native startup deliberately ignores cancellation until released.
            try await Task.sleep(for: .milliseconds(50))
            #expect(await runtime.records["exec-startup"] != nil)
            await runtime.releaseExecStartup()
            await #expect(throws: CancellationError.self) { try await starting.value }
            #expect(try await deleting.value.status == 204)
            #expect(await runtime.cancelledExecutions == 1)
            #expect(await gateway.execTasks.isEmpty)
            #expect(await gateway.execs.isEmpty)
        } catch {
            await runtime.releaseExecStartup()
            starting.cancel()
            _ = try? await starting.value
            throw error
        }
        await gateway.closeStreams()
    } catch {
        await runtime.releaseExecStartup()
        await gateway.closeStreams()
        throw error
    }
}

@Test func abandonedWaitResponseReleasesRetainedExit() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    await runtime.holdProcess(ControlledProcess())
    let gateway = Gateway(store: store, runtime: runtime)
    do {
        #expect(
            await gateway.handle(
                try Request(
                    method: "POST", uri: "/containers/create?name=wait-lifetime",
                    body: JSON.object(["Image": "alpine:3.22"]).data())
            ).status == 201)
        #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/wait-lifetime/start")).status == 204)
        let record = try store.container("wait-lifetime")
        let runID = try #require(record.runID)
        let observations = await gateway.observedExits
        var response: Response? = await gateway.handle(
            try Request(method: "POST", uri: "/containers/wait-lifetime/wait?condition=next-exit"))
        #expect(response?.stream != nil)
        observations.finish(runID, code: 31)
        observations.started(container: record.id, runID: "replacement-run")
        #expect(observations.code(runID) == 31)
        response = nil
        #expect(observations.code(runID) == nil)
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

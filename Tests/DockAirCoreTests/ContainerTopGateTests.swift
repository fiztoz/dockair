import Foundation
import Synchronization
import Testing

@testable import DockAirCore

@Test func containerTopTrailingSlashAndQueryStillHoldTheMutationGate() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let process = ControlledProcess()
    await runtime.holdProcess(process)
    let store = try Store(directory: directory)
    let gateway = Gateway(store: store, runtime: runtime)
    try #require(
        await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=top-gated",
                body: JSON.object(["Image": "alpine:3.22"]).data())
        ).status == 201)
    try #require(await gateway.handle(try Request(method: "POST", uri: "/containers/top-gated/start")).status == 204)
    await runtime.probe(code: 0, output: Data("dockair-top:42\nPID COMMAND\n1 sleep\n42 ps\n".utf8))
    await runtime.pauseExecStartup()
    let request = try Request(method: "GET", uri: "/v1.45/containers/top-gated/top/?ps_args=-ef")
    #expect(request.path == "/v1.45/containers/top-gated/top/")  // The query is already separate.
    let top = Task { await gateway.handle(request) }
    let mutationStarted = Mutex(false)
    let mutation = Task {
        try await eventually { await runtime.execStartupPending }
        mutationStarted.withLock { $0 = true }
        return await gateway.handle(
            try Request(method: "POST", uri: "/volumes/create", body: JSON.object(["Name": "top-gate-volume"]).data()))
    }
    do {
        try await eventually { mutationStarted.withLock { $0 } }
        try await Task.sleep(for: .milliseconds(100))
        #expect(store.snapshot().volumes.isEmpty, "a mutation ran while top's guest process was still suspended")
        await runtime.releaseExecStartup()
        #expect(await top.value.status == 200)
        #expect(try await mutation.value.status == 201)
        await process.finish(0)
        await gateway.closeStreams()
    } catch {
        await runtime.releaseExecStartup()
        top.cancel()
        mutation.cancel()
        _ = await top.value
        _ = try? await mutation.value
        await process.finish(0)
        await gateway.closeStreams()
        throw error
    }
}

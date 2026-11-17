import Foundation
import Synchronization
import Testing

@testable import DockAirCore

@Test(arguments: [
    "/containers/diff-gated/changes", "/v1.45/containers/diff-gated/changes/",
    "/v1.45//containers//diff-gated//changes//",
])
func containerDiffAliasesHoldTheMutationGate(path: String) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory)
    let gateway = Gateway(store: store, runtime: runtime)
    try #require(
        await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=diff-gated",
                body: JSON.object(["Image": "alpine:3.22"]).data())
        ).status == 201)
    await runtime.pauseContainerChanges()
    let diff = Task { await gateway.handle(try Request(method: "GET", uri: path)) }
    let mutationStarted = Mutex(false)
    let mutation = Task {
        try await eventually { await runtime.changesPending }
        mutationStarted.withLock { $0 = true }
        return await gateway.handle(
            try Request(method: "POST", uri: "/volumes/create", body: JSON.object(["Name": "diff-gate-volume"]).data()))
    }
    do {
        try await eventually { mutationStarted.withLock { $0 } }
        try await Task.sleep(for: .milliseconds(100))
        #expect(store.snapshot().volumes.isEmpty, "a mutation ran while diff was still comparing its snapshot")
        await runtime.releaseContainerChanges()
        #expect(try await diff.value.status == 200)
        #expect(try await mutation.value.status == 201)
        await gateway.closeStreams()
    } catch {
        await runtime.releaseContainerChanges()
        diff.cancel()
        mutation.cancel()
        _ = try? await diff.value
        _ = try? await mutation.value
        await gateway.closeStreams()
        throw error
    }
}

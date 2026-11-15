import Foundation
import Synchronization
import Testing

@testable import DockAirCore

/// `compose down` right after a failed parallel `up` lists containers while others are still
/// being created. A listing waits for creates in flight and queued behind them.
@Test func containerListingWaitsForPendingCreates() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.pauseCreate(failing: false)
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    func create(_ name: String) throws -> Request {
        try Request(
            method: "POST", uri: "/containers/create?name=\(name)",
            body: JSON.object(["Image": "alpine:3.22"]).data())
    }
    let first = try create("first")
    let second = try create("second")
    let creating = Task { await gateway.handle(first) }
    try await eventually { await runtime.createPending }
    let queued = Task { await gateway.handle(second) }
    try await eventually { await gateway.pendingCreates == 2 }
    let listed = Mutex<Response?>(nil)
    let listing = Task {
        let response = await gateway.handle(try Request(method: "GET", uri: "/containers/json?all=1"))
        listed.withLock { $0 = response }
    }
    try await Task.sleep(for: .milliseconds(200))
    #expect(listed.withLock { $0 } == nil)
    await runtime.releaseCreate()
    #expect(await creating.value.status == 201)
    #expect(await queued.value.status == 201)
    try await listing.value
    let names = try JSON.decode(try #require(listed.withLock { $0 }).body).array.flatMap { $0["Names"].strings }
    #expect(Set(names) == ["/first", "/second"])
    #expect(await gateway.pendingCreates == 0)
    await gateway.closeStreams()
}

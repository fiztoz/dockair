import Foundation
import Testing

@testable import DockAirCore

/// Moby's `httputils.BoolValue`: only empty, `0`, `no`, `false` and `none` are false, after
/// trimming and case-folding.
@Test func queryFlagsFollowMobysBoolValue() throws {
    func flag(_ value: String) throws -> Bool {
        let encoded = try #require(value.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        return try Request(method: "GET", uri: "/containers/json?all=" + encoded).flag("all")
    }
    for value in ["1", "true", "True", "TRUE", "yes", "on", "2", " true "] {
        #expect(try flag(value), "\(value)")
    }
    for value in ["", "0", "no", "false", "False", "FALSE", "None", " false ", "\tno\n"] {
        #expect(try !flag(value), "\(value)")
    }
    #expect(try !Request(method: "GET", uri: "/containers/json").flag("all"))
}

/// docker-py sends Python's `True` and `False`: `container.remove(force=True, v=True)` is
/// `DELETE /containers/ID?v=True&link=False&force=True`.
@Test func dockerPyBooleansForceTheRemovalOfARunningContainer() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.requireStoppedForDeletion()
    let store = try Store(directory: directory)
    let gateway = Gateway(store: store, runtime: runtime)
    let created = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=web", body: JSON.object(["Image": "alpine:3.22"]).data()))
    #expect(created.status == 201)
    var native = try await runtime.container("web")
    native["status"]["state"] = "running"
    await runtime.replaceSnapshot("web", with: native)
    // A false log option is not a request for it.
    let logs = await gateway.handle(
        try Request(method: "GET", uri: "/containers/web/logs?stdout=True&timestamps=False&details=False"))
    #expect(logs.status == 200 && logs.stream != nil)
    #expect(
        await gateway.handle(try Request(method: "GET", uri: "/containers/web/logs?stdout=True&timestamps=True"))
            .status == 501)
    let refused = await gateway.handle(
        try Request(method: "DELETE", uri: "/containers/web?v=False&link=False&force=False"))
    #expect(refused.status == 409, "\(String(decoding: refused.body, as: UTF8.self))")
    #expect(await runtime.forcedDeletes.isEmpty)
    let removed = await gateway.handle(
        try Request(method: "DELETE", uri: "/containers/web?v=True&link=False&force=True"))
    #expect(removed.status == 204, "\(String(decoding: removed.body, as: UTF8.self))")
    #expect(await runtime.forcedDeletes == ["web"])
    #expect(store.snapshot().containers.isEmpty)
}

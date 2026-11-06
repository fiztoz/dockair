import Foundation
import Testing

@testable import DockAirCore

struct ContainerSizeFixture: Sendable {
    let store: Store
    let runtime: FixtureRuntime
    let gateway: Gateway

    func create(_ name: String, labels: JSON = [:]) async throws -> ContainerRecord {
        let response = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=" + name,
                body: JSON.object(["Image": "alpine:3.22", "HostConfig": ["NetworkMode": "none"], "Labels": labels])
                    .data()))
        try #require(response.status == 201, "\(String(decoding: response.body, as: UTF8.self))")
        return try store.container(name)
    }

    func get(_ uri: String) async throws -> JSON {
        let response = await gateway.handle(try Request(method: "GET", uri: uri))
        try #require(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
        return try JSON.decode(response.body)
    }
}

func withContainerSizeFixture(_ body: (ContainerSizeFixture) async throws -> Void) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    await gateway.reconcile()
    do {
        try await body(ContainerSizeFixture(store: store, runtime: runtime, gateway: gateway))
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

@Test func containerSizeParsesMobyBooleanValues() throws {
    #expect(try !containerSizeRequested(Request(method: "GET", uri: "/containers/json")))
    for value in ["", "0", "no", "false", "none", "FALSE", "%20No%20", "%0Afalse%09"] {
        #expect(try !containerSizeRequested(Request(method: "GET", uri: "/containers/json?size=" + value)))
    }
    for value in ["1", "true", "TRUE", "yes", "t", "anything"] {
        #expect(try containerSizeRequested(Request(method: "GET", uri: "/containers/json?size=" + value)))
    }
    #expect(throws: APIError.self) {
        try containerSizeRequested(Request(method: "GET", uri: "/containers/json?size=1&size=1"))
    }
}

@Test func containerSizeDefaultAndFalseSkipMeasurementAndFields() async throws {
    try await withContainerSizeFixture { f in
        let record = try await f.create("unsized")
        await f.runtime.setContainerSize(record.runtimeName, 4096)
        for suffix in ["", "&size=0", "&size=false", "&size=none", "&size="] {
            let rows = try await f.get("/containers/json?all=1" + suffix).array
            #expect(rows.count == 1)
            #expect(rows[0].object["SizeRw"] == nil && rows[0].object["SizeRootFs"] == nil)
            let inspect = try await f.get("/containers/unsized/json?" + suffix)
            #expect(inspect.object["SizeRw"] == nil && inspect.object["SizeRootFs"] == nil)
        }
        #expect(await f.runtime.containerSizeQueries.isEmpty)
    }
}

@Test func containerSizeListInspectAndDiskUsageAgree() async throws {
    try await withContainerSizeFixture { f in
        let record = try await f.create("sized")
        await f.runtime.setContainerSize(record.runtimeName, 4096)
        let list = try await f.get("/v1.41/containers/json?all=1&size=1").array
        let df = try await f.get("/system/df?type=container")["Containers"].array
        #expect(list.count == 1 && df.count == 1)
        for entry in list + df {
            #expect(entry["SizeRw"] == 4096 && entry["SizeRootFs"] == 4096)
            #expect(entry["Id"].string == record.id)
        }
        for ref in [record.name, record.id, String(record.id.prefix(12))] {
            let inspect = try await f.get("/v1.45/containers/" + ref + "/json?size=true")
            #expect(inspect["SizeRw"] == 4096 && inspect["SizeRootFs"] == 4096)
            #expect(inspect["Id"].string == record.id)
        }
        #expect(await f.runtime.containerSizeQueries == Array(repeating: record.runtimeName, count: 5))
    }
}

@Test func containerSizeOnlyMeasuresSelectedVisibleContainers() async throws {
    try await withContainerSizeFixture { f in
        let selected = try await f.create("selected", labels: ["group": "chosen"])
        let excluded = try await f.create("excluded", labels: ["group": "other"])
        _ = try await f.create("hidden", labels: ["group": "chosen"])
        for record in [selected, excluded] {
            var native = try await f.runtime.container(record.runtimeName)
            native["status"]["state"] = "running"
            await f.runtime.replaceSnapshot(record.runtimeName, with: native)
            await f.runtime.setContainerSize(record.runtimeName, 8192)
        }
        let rows = try await f.get(#"/containers/json?size=1&filters={"label":["group=chosen"]}"#).array
        #expect(rows.count == 1)
        #expect(rows.first?["Id"].string == selected.id)
        #expect(rows.first?["SizeRw"] == 8192)
        #expect(await f.runtime.containerSizeQueries == [selected.runtimeName])
    }
}

@Test func containerSizeSkipsMissingAndReplacedNativesAndFallsBackOnFailure() async throws {
    try await withContainerSizeFixture { f in
        let missing = try await f.create("missing")
        let replaced = try await f.create("replaced")
        let failed = try await f.create("failed")
        await f.runtime.setContainerSize(missing.runtimeName, 123)
        await f.runtime.setContainerSize(replaced.runtimeName, 456)
        try await f.runtime.delete(missing.runtimeName, force: true)
        var native = try await f.runtime.container(replaced.runtimeName)
        native["configuration"]["labels"]["io.dockair.id"] = "foreign-owner"
        await f.runtime.replaceSnapshot(replaced.runtimeName, with: native)
        let rows = try await f.get("/containers/json?all=1&size=1").array
        #expect(rows.count == 3)
        #expect(rows.allSatisfy { $0["SizeRw"] == 0 && $0["SizeRootFs"] == 0 })
        for name in [missing.name, replaced.name, failed.name] {
            let inspect = try await f.get("/containers/" + name + "/json?size=1")
            #expect(inspect["SizeRw"] == 0 && inspect["SizeRootFs"] == 0)
        }
        #expect(await f.runtime.containerSizeQueries == [failed.runtimeName, failed.runtimeName])
    }
}

@Test func containerSizeCancellationStopsBeforeNextMeasurement() async throws {
    try await withContainerSizeFixture { f in
        for name in ["first", "second"] {
            let record = try await f.create(name)
            await f.runtime.setContainerSize(record.runtimeName, 1)
        }
        await f.runtime.pauseContainerSize()
        let task = Task { await f.gateway.handle(try Request(method: "GET", uri: "/containers/json?all=1&size=1")) }
        do {
            try await eventually { await f.runtime.containerSizePending }
            task.cancel()
            await f.runtime.releaseContainerSize()
            #expect(try await task.value.status != 200)
            #expect(await f.runtime.containerSizeQueries.count == 1)
        } catch {
            task.cancel()
            await f.runtime.releaseContainerSize()
            _ = try? await task.value
            throw error
        }
    }
}

@Test func containerSizeRejectsDuplicateOptionsBeforeLookup() async throws {
    try await withContainerSizeFixture { f in
        for uri in ["/containers/json?size=0&size=1", "/containers/missing/json?size=1&size=1"] {
            let response = await f.gateway.handle(try Request(method: "GET", uri: uri))
            #expect(response.status == 400)
        }
        #expect(await f.runtime.containerSizeQueries.isEmpty)
        #expect(
            await f.gateway.handle(try Request(method: "GET", uri: "/containers/missing/json?size=1")).status == 404)
    }
}

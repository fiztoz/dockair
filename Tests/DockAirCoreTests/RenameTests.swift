import Foundation
import Testing

@testable import DockAirCore

@Test func renamePreservesNativeIdentityAndAllowsComposeNameReuse() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    let config: JSON = ["Image": "alpine:3.22", "Labels": ["image": "not-the-image", "team": "web"]]
    let created = await gateway.handle(
        try Request(method: "POST", uri: "/containers/create?name=compose-web", body: config.data()))
    let id = try JSON.decode(created.body)["Id"].string
    #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/" + id + "/start")).status == 204)
    let native = try await runtime.container("compose-web")
    let renamed = await gateway.handle(
        try Request(method: "POST", uri: "/containers/" + id + "/rename?name=retired-web"))
    #expect(renamed.status == 204)
    #expect(try store.container("retired-web").id == id)
    #expect(try store.container(id).runtimeName == "compose-web")
    #expect(try await runtime.container("compose-web") == native)
    #expect(try store.container(id).config["Labels"]["image"] == "not-the-image")
    let replacement = await gateway.handle(
        try Request(method: "POST", uri: "/containers/create?name=compose-web", body: config.data()))
    #expect(replacement.status == 201)
    let record = try store.container("compose-web")
    #expect(record.id != id && record.runtimeName != "compose-web")
    #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/compose-web/start")).status == 204)
    #expect(await gateway.handle(try Request(method: "DELETE", uri: "/containers/retired-web?force=1")).status == 204)
    #expect(try await runtime.container(record.runtimeName)["status"]["state"].string == "running")
    let persisted = try JSONDecoder().decode(
        Snapshot.self, from: Data(contentsOf: URL(fileURLWithPath: directory + "/state.json")))
    #expect(persisted.containers[record.id]?.name == "compose-web")
    let events = await gateway.eventHistory.events.filter {
        $0["Actor"]["ID"] == .string(id) && ($0["Action"] == "rename" || $0["Action"] == "destroy")
    }
    #expect(events.map { $0["Action"].string } == ["rename", "destroy"])
    #expect(
        events.map { $0["Actor"]["Attributes"] } == [
            ["name": "retired-web", "oldName": "/compose-web", "image": "alpine:3.22", "team": "web"],
            ["name": "retired-web", "image": "alpine:3.22", "team": "web"],
        ])
    await gateway.closeStreams()
}

@Test func renameValidatesOwnershipNamesAndPersistence() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    for name in ["first", "second"] {
        #expect(
            await gateway.handle(
                try Request(
                    method: "POST", uri: "/containers/create?name=" + name,
                    body: JSON.object(["Image": "alpine:3.22"]).data())
            ).status == 201)
    }
    for (suffix, status) in [
        ("", 400), ("?name=bad/name", 400), ("?name=second", 409),
        ("?name=SECOND", 409), ("?name=first", 409), ("?name=x&name=y", 400), ("?name=ok&extra=1", 400),
    ] {
        #expect(
            await gateway.handle(try Request(method: "POST", uri: "/containers/first/rename" + suffix)).status == status
        )
    }
    let id = try store.container("first").id
    let path = directory + "/state.json"
    try FileManager.default.removeItem(atPath: path)
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
    #expect(
        await gateway.handle(try Request(method: "POST", uri: "/containers/first/rename?name=renamed")).status == 500)
    #expect(try store.container(id).name == "first")
    var native = try await runtime.container("first")
    native["configuration"]["labels"]["io.dockair.id"] = "foreign"
    await runtime.replaceSnapshot("first", with: native)
    #expect(
        await gateway.handle(try Request(method: "POST", uri: "/containers/first/rename?name=renamed")).status == 409)
    #expect(try store.container(id).name == "first")
    #expect(await gateway.eventHistory.events.filter { $0["Action"] == "rename" }.isEmpty)
    await gateway.closeStreams()
}

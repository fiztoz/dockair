import Foundation
import Testing

@testable import DockAirCore

@Test func dockerodeCreateQueryEchoesDoNotBecomeContainerConfiguration() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory)
    let gateway = Gateway(store: store, runtime: runtime)
    for (name, echoes) in [("ordinary", false), ("dockerode", true)] {
        var config: JSON = ["Image": "alpine:3.22"]
        if echoes {
            config["name"] = .string(name)
            config["platform"] = "linux/arm64"
        }
        let response = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=" + name + "&platform=linux/arm64", body: config.data()))
        #expect(response.status == 201, "\(String(decoding: response.body, as: UTF8.self))")
        let record = store.snapshot().containers.values.first { $0.name == name }
        #expect(record?.platform == "linux/arm64")
        #expect(record?.config["name"] == .null && record?.config["platform"] == .null)
    }
}

@Test func dockerodeExecTransportHintsDoNotChangeStdinAttachment() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    #expect(
        await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=exec-client",
                body: JSON.object(["Image": "alpine:3.22"]).data()
            )
        ).status == 201)
    #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/exec-client/start")).status == 204)
    for (body, status) in [
        (JSON.object(["Tty": false]), 101),
        (JSON.object(["Tty": false, "stdin": true, "hijack": true]), 101),
        (JSON.object(["Tty": false, "stdin": "true"]), 400),
        (JSON.object(["Tty": false, "hijack": 1]), 400),
        (JSON.object(["Tty": false, "stdin": true, "Detach": true]), 200),
    ] {
        let created = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/exec-client/exec",
                body: JSON.object([
                    "Cmd": ["echo", "ready"], "AttachStdout": true, "AttachStdin": false,
                ]).data()))
        let id = try JSON.decode(created.body)["Id"].string
        let response = await gateway.handle(
            try Request(method: "POST", uri: "/exec/" + id + "/start", body: body.data()))
        #expect(response.status == status, "\(String(decoding: response.body, as: UTF8.self))")
        #expect(await gateway.execs[id]?.request["AttachStdin"].bool == false)
        if status == 200 { #expect(response.upgrade == nil && response.body.isEmpty) }
    }
    await gateway.closeStreams()
}

@Test func inspectedPortBindingsReportTheNativeWildcardAddress() throws {
    for ip in [JSON.string("127.0.0.1"), .null, .string("")] {
        var binding: JSON = ["HostPort": "49152"]
        if ip != .null { binding["HostIp"] = ip }
        let config: JSON = ["HostConfig": ["PortBindings": ["8080/tcp": .array([binding])]]]
        let record = ContainerRecord(
            id: newID(), name: "ports", runtimeName: "ports", created: nowString(),
            config: config, platform: "", mounts: [])
        let expected = ip.isEmpty ? "0.0.0.0" : ip.string
        #expect(try publishedPorts(config["HostConfig"]) == [expected + ":49152:8080/tcp"])
        let (summary, inspected) = dockerPorts(record)
        #expect(summary.array.first?["IP"].string == expected)
        #expect(inspected["8080/tcp"].array.first?["HostIp"].string == expected)
        #expect(inspected["8080/tcp"].array.first?["HostPort"].string == "49152")
    }
}

@Test func dockerodeCreateRejectsConflictingOrMalformedQueryEchoes() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    for (query, field, value) in [
        ("?name=expected", "name", JSON.string("different")),
        ("", "name", JSON.string("body-only")),
        ("?name=expected", "name", JSON.integer(123)),
        ("?platform=linux/arm64", "platform", JSON.string("linux/amd64")),
        ("?platform=linux/arm64", "platform", JSON.array(["linux/arm64"])),
    ] {
        var config: JSON = ["Image": "alpine:3.22"]
        config[field] = value
        #expect(
            await gateway.handle(
                try Request(
                    method: "POST", uri: "/containers/create" + query, body: config.data())
            ).status == 400)
    }
    #expect(await runtime.createCount == 0)
}

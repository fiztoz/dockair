import Foundation
import Testing

@testable import DockAirCore

@Test func multipleNetworkValidationAndOrdering() throws {
    let blueID = newID()
    let greenID = newID()
    let networks: [String: JSON] = [
        blueID: ["ID": .string(blueID), "Name": "blue"], greenID: ["ID": .string(greenID), "Name": "green"],
    ]
    var config: JSON = [
        "Image": "alpine", "HostConfig": ["NetworkMode": .string(greenID)],
        "NetworkingConfig": [
            "EndpointsConfig": .object([
                blueID: ["NetworkID": .string(blueID), "Aliases": ["front"]],
                "green": ["NetworkID": .string(greenID), "Aliases": ["back"]],
            ])
        ],
    ]
    try validateCreate(config)
    #expect(try resolveContainerNetwork(&config, networks: networks) == "green")
    let record = ContainerRecord(
        id: newID(), name: "client", runtimeName: "client", created: "", config: config, platform: "", mounts: [])
    #expect(containerNetworkOrder(record, primary: "green") == ["green", "blue"])
    #expect(config["NetworkingConfig"]["EndpointsConfig"]["blue"]["Aliases"] == ["front"])
    #expect(primaryServiceDNSNetwork(record, networks: networks)?["ID"].string == greenID)
    var defaultSelection = config
    defaultSelection["HostConfig"] = [:]
    #expect(try resolveContainerNetwork(&defaultSelection, networks: networks) == "blue")
    var mismatchedPrimary = config
    mismatchedPrimary["HostConfig"] = ["NetworkMode": "bridge"]
    #expect(throws: APIError.self) { try resolveContainerNetwork(&mismatchedPrimary, networks: networks) }
    for endpoints: JSON in [
        .object(["blue": [:], blueID: [:]]), ["blue": [:], "bridge": [:]], ["blue": [:], "none": [:]],
        ["blue": [:], "foreign": [:]], ["blue": [:], "green": ["NetworkID": "foreign"]],
    ] {
        var invalid: JSON = ["NetworkingConfig": ["EndpointsConfig": endpoints]]
        #expect(throws: APIError.self) { try resolveContainerNetwork(&invalid, networks: networks) }
    }
    let allowed = Dictionary(uniqueKeysWithValues: (0..<4).map { ("net\($0)", JSON.object([:])) })
    try validateCreate(["Image": "alpine", "NetworkingConfig": ["EndpointsConfig": .object(allowed)]])
    let tooMany = Dictionary(uniqueKeysWithValues: (0..<5).map { ("net\($0)", JSON.object([:])) })
    #expect(throws: APIError.self) {
        try validateCreate(["Image": "alpine", "NetworkingConfig": ["EndpointsConfig": .object(tooMany)]])
    }
}

@Test func multipleNetworkInspectionDeletionAndUnsupportedChanges() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory)
    let gateway = Gateway(store: store, runtime: runtime)
    for name in ["blue", "green"] {
        #expect(
            await gateway.handle(
                try Request(method: "POST", uri: "/networks/create", body: JSON.object(["Name": .string(name)]).data())
            ).status == 201)
    }
    let response = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=dual",
            body: JSON.object([
                "Image": "alpine", "HostConfig": ["NetworkMode": "blue"],
                "NetworkingConfig": [
                    "EndpointsConfig": ["blue": ["Aliases": ["front"]], "green": ["Aliases": ["back"]]]
                ],
            ]).data()))
    #expect(response.status == 201)
    let id = try JSON.decode(response.body)["Id"].string
    let record = try store.container(id)
    let resolver = try #require(record.serviceDNSPath)
    let inspect = await gateway.handle(try Request(method: "GET", uri: "/containers/\(id)/json"))
    let endpoints = try JSON.decode(inspect.body)["NetworkSettings"]["Networks"]
    #expect(Set(endpoints.object.keys) == ["blue", "green"])
    #expect(endpoints["green"]["Aliases"] == ["back"])
    #expect(try JSON.decode(inspect.body)["NetworkSettings"]["IPAddress"] == endpoints["blue"]["IPAddress"])
    let before = try JSON.encode(store.snapshot())
    let creates = await runtime.createCount
    for operation in ["connect", "disconnect"] {
        let rejected = await gateway.handle(
            try Request(
                method: "POST", uri: "/networks/green/\(operation)",
                body: JSON.object(["Container": .string(id)]).data()))
        #expect(rejected.status == 501)
        #expect(try JSON.decode(rejected.body)["message"].string.contains("recreate"))
    }
    #expect(try JSON.encode(store.snapshot()) == before)
    #expect(await runtime.createCount == creates)
    let green = try #require(await runtime.networks().first { $0["id"].string == "green" })
    var replaced = green
    replaced["configuration"] = ["labels": ["io.dockair.id": "foreign"]]
    await runtime.replaceNetwork("green", with: replaced)
    let starts = await runtime.startCount
    #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/\(id)/start")).status == 409)
    #expect(await runtime.startCount == starts)
    let rejectedCreate = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=another-dual", body: record.config.data()))
    #expect(rejectedCreate.status == 409)
    #expect(await runtime.createCount == creates)
    #expect(try JSON.encode(store.snapshot()) == before)
    await runtime.replaceNetwork("green", with: green)
    for name in ["blue", "green"] {
        #expect(await gateway.handle(try Request(method: "DELETE", uri: "/networks/\(name)")).status == 409)
    }
    #expect(await gateway.handle(try Request(method: "DELETE", uri: "/containers/\(id)?force=true")).status == 204)
    #expect(!FileManager.default.fileExists(atPath: resolver))
    for name in ["blue", "green"] {
        #expect(await gateway.handle(try Request(method: "DELETE", uri: "/networks/\(name)")).status == 204)
    }
    await gateway.closeStreams()
}

@Test func serviceDNSReportsWhenTheHostCannotReachItsHelper() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory)
    let gateway = Gateway(store: store, runtime: runtime)
    #expect(
        await gateway.handle(
            try Request(method: "POST", uri: "/networks/create", body: JSON.object(["Name": "blue"]).data())
        ).status == 201)
    await runtime.failDNSResolver(POSIXError(.EPIPE))
    let response = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=client",
            body: JSON.object(["Image": "alpine", "HostConfig": ["NetworkMode": "blue"]]).data()))
    #expect(response.status == 502)
    let message = try JSON.decode(response.body)["message"].string
    #expect(message.contains("cannot send to 10.0.0.") && message.contains("Broken pipe"))
    #expect(message.contains("VPN or firewall"))
    #expect(store.snapshot().containers.isEmpty)
    await gateway.closeStreams()
}

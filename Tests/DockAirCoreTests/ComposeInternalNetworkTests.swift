import Foundation
import Testing

@testable import DockAirCore

@Test func composeInternalNetworkReusesCompatibleModesAndRequiresDownForChanges() async throws {
    try await withComposeRecreationFixture { _, store, _, _, socket in
        var model: JSON = [
            "name": "privacy", "networks": ["lane": ["name": "privacy_lane"]],
            "services": ["app": ["image": "alpine", "networks": ["lane": nil]]],
        ]
        func engine(_ config: JSON) throws -> ComposeOrchestrator {
            try ComposeOrchestrator(project: ComposeProject(config: config.data()), socket: socket)
        }
        let routed = try engine(model)
        try await routed.run(.up(wait: false))
        let old = try store.container("privacy-app-1")
        let originalID = try #require(store.snapshot().networks.keys.first)
        // Old routed networks may have no stored Internal property.
        try store.update { $0.networks[originalID]?["Internal"] = nil }
        model["networks"]["lane"]["internal"] = false
        try await engine(model).run(.up(wait: false))
        #expect(try store.container(old.name).id == old.id)
        model["networks"]["lane"]["internal"] = "yes"
        #expect(throws: APIError.self) { try engine(model) }
        model["networks"]["lane"]["internal"] = true
        let isolated = try engine(model)
        try await expectComposeFailure(409, containing: "changed its internal setting") {
            try await isolated.run(.up(wait: false))
        }
        #expect(try store.container(old.name).id == old.id)
        #expect(Set(store.snapshot().networks.keys) == [originalID])
        try await isolated.run(.down)
        try await isolated.run(.up(wait: false))
        let isolatedID = try #require(store.snapshot().networks.keys.first)
        #expect(isolatedID != originalID)
        #expect(store.snapshot().networks[isolatedID]?["Internal"] == true)
        let app = try store.container(old.name)
        #expect(app.hasOnlyInternalNetworks)
        try await isolated.run(.up(wait: false))
        #expect(try store.container(old.name).id == app.id)
        try await expectComposeFailure(409, containing: "changed its internal setting") {
            try await routed.run(.up(wait: false))
        }
        try await routed.run(.down)
        #expect(store.snapshot().networks.isEmpty)
    }
}

@Test func composeInternalNetworkInheritsExternalModeAndUpgradesLegacyGuests() async throws {
    try await withComposeRecreationFixture { _, store, runtime, gateway, socket in
        let created = await gateway.handle(
            try Request(method: "POST", uri: "/networks/create", body: JSON.object(["Name": "provider"]).data()))
        try #require(created.status == 201)
        let externalID = try JSON.decode(created.body)["Id"].string
        var model: JSON = [
            "name": "consumer", "networks": ["external": ["name": "provider", "external": true]],
            "services": ["app": ["image": "alpine", "networks": ["external": nil]]],
        ]
        let implicit = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        model["networks"]["external"]["internal"] = true
        let explicitlyInternal = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        try await expectComposeFailure(409, containing: "must be internal") {
            try await explicitlyInternal.run(.up(wait: false))
        }
        #expect(store.snapshot().containers.isEmpty)
        // Simulate an external network whose live Apple configuration supplies the mode.
        var live = try #require(await runtime.networkRecords["provider"])
        live["configuration"]["mode"] = "hostOnly"
        await runtime.replaceNetwork("provider", with: live)
        try await implicit.run(.up(wait: false))
        let app = try store.container("consumer-app-1")
        #expect(app.hasOnlyInternalNetworks)
        try await explicitlyInternal.run(.up(wait: false))
        #expect(try store.container(app.name).id == app.id)
        try store.update {
            $0.containers[app.id]?.internalAttachments = nil
            $0.containers[app.id]?.config["Labels"]["com.dockair.compose.internal-network-ids"] = nil
        }
        try await implicit.run(.up(wait: false))
        let upgraded = try store.container(app.name)
        #expect(upgraded.id != app.id && upgraded.hasOnlyInternalNetworks)
        try await implicit.run(.down)
        #expect(Set(store.snapshot().networks.keys) == [externalID])
        #expect(await runtime.networkRecords["provider"] == live)
    }
}

@Test func internalNetworkDefersPortPublicationUntilAnEligibleAttachmentExists() async throws {
    try await withComposeRecreationFixture { _, store, runtime, gateway, _ in
        for (name, isolated) in [("private-net", true), ("public-net", false)] {
            let created = await gateway.handle(
                try Request(
                    method: "POST", uri: "/networks/create",
                    body: JSON.object(["Name": .string(name), "Internal": .bool(isolated)]).data()))
            try #require(created.status == 201)
        }
        let bindings: JSON = ["80/tcp": [["HostIp": "127.0.0.1", "HostPort": ""]], "81/udp": [["HostPort": "43896"]]]
        let config: JSON = [
            "Image": "alpine", "ExposedPorts": ["80/tcp": [:], "81/udp": [:]],
            "HostConfig": ["NetworkMode": "private-net", "PortBindings": bindings],
            "NetworkingConfig": ["EndpointsConfig": ["private-net": ["GwPriority": 10]]],
        ]
        try #require(
            await gateway.handle(
                try Request(method: "POST", uri: "/containers/create?name=test-app", body: config.data())
            ).status == 201)
        let prior = try store.container("test-app")
        let inspect = containerInspect(prior, nil, networks: store.snapshot().networks)
        #expect(inspect["HostConfig"]["PortBindings"] == bindings)
        #expect(inspect["Config"]["ExposedPorts"] == config["ExposedPorts"])
        #expect(inspect["NetworkSettings"]["Ports"] == [:])
        #expect(dockerPorts(prior).0 == [])
        #expect(!reservedHostPorts(snapshot: store.snapshot(), native: []).contains("43896/udp"))

        let connection = await gateway.handle(
            try Request(
                method: "POST", uri: "/networks/public-net/connect", body: JSON.object(["Container": "test-app"]).data()
            ))
        try #require(connection.status == 200, Comment(rawValue: String(decoding: connection.body, as: UTF8.self)))
        let staged = try store.container(prior.id)
        #expect(!staged.hasOnlyInternalNetworks)
        #expect(staged.config["HostConfig"]["NetworkMode"] == "private-net")
        #expect(containerNetworkOrder(staged, primary: "private-net") == ["public-net", "private-net"])
        #expect(
            try await runtime.container(staged.runtimeName)["status"]["networks"].array.first?["network"]
                == "public-net")
        let ports = dockerPorts(staged).1
        #expect(UInt16(ports["80/tcp"].array.first?["HostPort"].string ?? "") ?? 0 > 0)
        #expect(ports["81/udp"].array.first?["HostPort"] == "43896")
    }
}

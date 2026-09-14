import Foundation
import Testing

@testable import DockAirCore

@Test(arguments: [false, true])
func cachedWorkspaceBindsPreserveSourceAndAccess(readOnly: Bool) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let source = directory + "/workspace"
    try privateDirectory(source)
    let config: JSON = [
        "Image": "alpine:3.22", "Cmd": ["sleep", "300"],
        "HostConfig": [
            "NetworkMode": "none",
            "Mounts": [
                [
                    "Type": "bind", "Source": .string(source), "Target": "/workspaces/project",
                    "ReadOnly": .bool(readOnly), "Consistency": "cached",
                ]
            ],
        ],
    ]
    let response = await gateway.handle(
        try Request(method: "POST", uri: "/containers/create?name=cached-workspace", body: config.data()))
    try #require(response.status == 201)
    let id = try JSON.decode(response.body)["Id"].string
    let record = try store.container(id)
    let mount = try #require(record.mounts.first)
    #expect(mount.source == URL(fileURLWithPath: source).resolvingSymlinksInPath().path)
    #expect(mount.destination == "/workspaces/project")
    #expect(mount.rw == !readOnly)
    #expect(record.config["HostConfig"]["Mounts"].array[0]["Consistency"] == "cached")
    #expect(store.snapshot().volumes.isEmpty)
    #expect(await runtime.createCount == 1)
}

@Test func unsupportedMountConsistencyFailsBeforeCreation() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    for (type, consistency, status): (String, JSON, Int) in [
        ("bind", "delegated", 501), ("bind", "consistent", 501), ("bind", "unknown", 501),
        ("volume", "cached", 501), ("bind", true, 400), ("bind", 1, 400),
    ] {
        let config: JSON = [
            "Image": "alpine:3.22", "Cmd": ["sleep", "300"],
            "HostConfig": [
                "Mounts": [
                    [
                        "Type": .string(type), "Source": .string(directory), "Target": "/workspace",
                        "Consistency": consistency,
                    ]
                ]
            ],
        ]
        let response = await gateway.handle(
            try Request(method: "POST", uri: "/containers/create?name=unsupported-cache", body: config.data()))
        #expect(response.status == status)
    }
    #expect(await runtime.createCount == 0)
    #expect(store.snapshot().containers.isEmpty)
    #expect(store.snapshot().volumes.isEmpty)
}

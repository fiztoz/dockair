import ContainerResource
import Containerization
import Foundation
import Testing

@testable import DockAirCore

@Test(arguments: ["", "cached", "delegated"], [false, true])
func structuredBindConsistencyPreservesSourceAndAccess(consistency: String, readOnly: Bool) async throws {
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
                    "ReadOnly": .bool(readOnly), "Consistency": .string(consistency),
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
    let inspect = await gateway.handle(try Request(method: "GET", uri: "/containers/\(id)/json"))
    let view = try JSON.decode(inspect.body)
    #expect(view["HostConfig"]["Mounts"].array[0]["Consistency"].string == consistency)
    #expect(view["Mounts"].array[0]["RW"].bool == !readOnly)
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
        ("bind", "default", 501), ("bind", "consistent", 501), ("bind", "unknown", 501),
        ("bind", "CACHED", 501), ("tmpfs", "delegated", 501),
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
        if consistency == "default" || consistency == "consistent" {
            #expect(try JSON.decode(response.body)["message"].string.contains("immediate host/guest consistency"))
        }
    }
    #expect(await runtime.createCount == 0)
    #expect(store.snapshot().containers.isEmpty)
    #expect(store.snapshot().volumes.isEmpty)
}

@Test func shortBindConsistencyPreservesModeAndRejectsInvalidCombinations() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let root = directory + "/state"
    let store = try Store(directory: root)
    let gateway = Gateway(store: store, runtime: runtime)
    let source = directory + "/workspace"
    func create(_ spec: String) async throws -> Response {
        let config: JSON = ["Image": "alpine", "HostConfig": ["NetworkMode": "none", "Binds": [.string(spec)]]]
        return await gateway.handle(try Request(method: "POST", uri: "/containers/create", body: config.data()))
    }
    for mode in [
        "default", "unknown", "ro,rw,cached", "cached,consistent", "delegated,delegated", "Z,z,cached", ",cached",
    ] {
        #expect(try await create(source + ":/workspace:" + mode).status == 501)
    }
    let strict = try await create(source + ":/workspace:ro,consistent")
    #expect(strict.status == 501)
    #expect(try JSON.decode(strict.body)["message"].string.contains("immediate host/guest consistency"))
    #expect(try await create("named:/workspace:cached").status == 501)
    #expect(try await create("./workspace:/workspace:delegated").status != 201)
    #expect(!FileManager.default.fileExists(atPath: source))
    #expect(store.snapshot().volumes.isEmpty)
    #expect(await runtime.createCount == 0)
    for (mode, writable) in [("delegated", true), ("cached,Z,rw", true), ("ro,delegated", false)] {
        let spec = source + ":/workspace:" + mode
        let created = try await create(spec)
        try #require(created.status == 201)
        let id = try JSON.decode(created.body)["Id"].string
        let inspect = await gateway.handle(try Request(method: "GET", uri: "/containers/\(id)/json"))
        let view = try JSON.decode(inspect.body)
        let mount = try #require(view["Mounts"].array.first)
        #expect(view["HostConfig"]["Binds"].strings == [spec])
        #expect(mount["Mode"].string == mode && mount["RW"].bool == writable)
        #expect(mount["Type"] == "bind" && mount["Destination"] == "/workspace")
        #expect(mount["Source"].string == URL(fileURLWithPath: source).resolvingSymlinksInPath().path)
        let saved = try Data(contentsOf: URL(fileURLWithPath: root + "/state.json"))
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: saved)
        #expect(try snapshot.container(id).mounts.first?.docker == mount)
    }
}

@Test func ownershipGuestMarksOnlyDeclaredDirectoryBinds() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let share = directory + "/photos"
    let file = directory + "/injected"
    try privateDirectory(share)
    try Data().write(to: URL(fileURLWithPath: file))
    let mounts = [
        Filesystem.virtiofs(source: share, destination: "/data", options: []),
        Filesystem.virtiofs(source: share, destination: "/readonly", options: ["ro"]),
        Filesystem.virtiofs(source: share, destination: "/named", options: []),
        Filesystem.virtiofs(source: file, destination: "/file", options: []),
        Filesystem.virtiofs(source: file, destination: "/etc/hosts", options: ["ro"]),
    ]
    let binds = [
        ResolvedMount(type: "bind", name: "", source: share, destination: "/data", rw: true, anonymous: false),
        ResolvedMount(type: "bind", name: "", source: share, destination: "/readonly", rw: false, anonymous: false),
        ResolvedMount(type: "volume", name: "named", source: share, destination: "/named", rw: true, anonymous: false),
        ResolvedMount(type: "bind", name: "", source: file, destination: "/file", rw: true, anonymous: false),
    ]
    let marker = "x-dockair.bind-ownership"
    #expect(try nativeShareMounts(mounts).allSatisfy { !$0.options.contains(marker) })
    let result = try nativeShareMounts(mounts, ownershipBinds: binds)
    #expect(Set(result.filter { $0.options.contains(marker) }.map(\.destination)) == ["/data", "/readonly"])
    #expect(result.first { $0.destination == "/readonly" }?.options.readonly == true)
}

@Test(arguments: [true, false])
func nativeBindConsistencyPreservesPerTargetAccessForSharedSources(writableFirst: Bool) throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let share = directory + "/workspace"
    try privateDirectory(share)
    let alias = directory + "/alias"
    try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: share)
    let firstFile = directory + "/first"
    let secondFile = directory + "/second"
    try Data().write(to: URL(fileURLWithPath: firstFile))
    try Data().write(to: URL(fileURLWithPath: secondFile))
    let spacer = Filesystem.tmpfs(destination: "/tmp", options: [])
    for (source, other, isDirectory) in [
        (share, alias, true), (firstFile, firstFile, false), (firstFile, secondFile, false),
    ] {
        let writable = Filesystem.virtiofs(source: source, destination: "/rw", options: [])
        let readOnly = Filesystem.virtiofs(source: other, destination: "/ro", options: ["ro"])
        let requested = writableFirst ? [writable, spacer, readOnly] : [readOnly, spacer, writable]
        let actual = try nativeShareMounts(requested)
        let expected = isDirectory ? [readOnly, spacer, writable] : [writable, spacer, readOnly]
        #expect(actual.map(\.destination) == expected.map(\.destination))
        #expect(actual.map(\.source) == expected.map(\.source))
        #expect(actual.map(\.options) == expected.map(\.options))
    }
}

@Test(arguments: [true, false], [true, false])
func nativeBindConsistencyUsesOnlyTheRequestedWorkspaceForFileAndDirectory(directoryRO: Bool, fileRO: Bool) throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let workspace = directory + "/workspace"
    try privateDirectory(workspace)
    let file = workspace + "/file"
    try Data().write(to: URL(fileURLWithPath: file))
    let alias = directory + "/workspace-alias"
    try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: workspace)
    let parent = Filesystem.virtiofs(source: alias, destination: "/workspace", options: directoryRO ? ["ro"] : [])
    let child = Filesystem.virtiofs(source: file, destination: "/file", options: fileRO ? ["ro"] : [])
    let tag = try Containerization.Mount.share(source: workspace, destination: "/").tagHash
    for requested in [[parent, child], [child, parent]] {
        let result = try nativeShareMounts(requested)
        let exports = result.filter(\.isVirtiofs)
        #expect(exports.first?.source == file && exports.first?.options == child.options)
        #expect(exports.map(\.source) == (fileRO && !directoryRO ? [file, alias] : [file]))
        #expect(exports.last?.options.readonly == (directoryRO && fileRO))
        let binds = result.filter(\.isTmpfs)
        try #require(binds.count == 1)
        #expect(binds[0].source == "/run/virtiofs/" + tag)
        #expect(binds[0].destination == parent.destination && binds[0].options == ["bind"] + parent.options)
    }
}

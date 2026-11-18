import Foundation
import Testing

@testable import DockAirCore

private func listedVolumes(_ gateway: Gateway, _ filters: JSON) async throws -> Response {
    let text = String(decoding: try filters.data(), as: UTF8.self)
    let encoded = try #require(text.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
    return await gateway.handle(try Request(method: "GET", uri: "/v1.45/volumes?filters=" + encoded))
}

@Test func volumeListDanglingValidatesEvenOnEmptyStore() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let gateway = Gateway(store: try Store(directory: directory), runtime: FixtureRuntime())
    let bad: [JSON] = [
        [], [:], ["true": false], [""], ["typo"], ["TRUE"], ["true", "0"], ["1", "false", "typo"], [true],
    ]
    for values in bad {
        let response = try await listedVolumes(gateway, ["dangling": values])
        #expect(response.status == 400, "expected a client error for \(values)")
    }
    let response = try await listedVolumes(gateway, [:])
    #expect(response.status == 200)
    #expect(try JSON.decode(response.body) == ["Volumes": [], "Warnings": []])
}

private struct VolumeListFixture {
    let gateway: Gateway
    let store: Store
    let containerID: String
    let anonymous: String

    init(_ directory: String) async throws {
        store = try Store(directory: directory + "/store")
        gateway = Gateway(store: store, runtime: FixtureRuntime())
        for name in ["idle", "used"] {
            _ = try store.createVolume(name: name, labels: ["team": "test"])
        }
        let created = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=owner",
                body: JSON.object([
                    "Image": "alpine:3.22", "HostConfig": ["Binds": ["used:/work"]], "Volumes": ["/anon": [:]],
                ]).data()))
        try #require(created.status == 201)
        containerID = try JSON.decode(created.body)["Id"].string
        anonymous = try #require(store.container(containerID).mounts.first(where: { $0.anonymous })?.name)
    }
}

@Test func volumeListDanglingClassifiesReferencesAndComposesFilters() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let f = try await VolumeListFixture(directory)
    let used = [f.anonymous, "used"].sorted()
    let all = (used + ["idle"]).sorted()
    func names(_ filters: JSON) async throws -> [String] {
        let response = try await listedVolumes(f.gateway, filters)
        try #require(response.status == 200)
        let json = try JSON.decode(response.body)
        #expect(json["Warnings"] == [])
        return json["Volumes"].array.map { $0["Name"].string }
    }
    let cases: [(JSON, [String])] = [
        ([:], all), (["dangling": ["true", "1", "true"]], ["idle"]), (["dangling": ["false", "0"]], used),
        (["dangling": ["typo", "true"]], ["idle"]), (["dangling": ["typo", "0"]], used),
        (["dangling": ["false": false, "1": true]], ["idle"]),
        (["dangling": ["false"], "driver": ["local"], "label": ["team=test"]], ["used"]),
        (["dangling": ["true"], "name": ["used"]], []),
    ]
    for (filters, expected) in cases { #expect(try await names(filters) == expected) }
    // A stopped record still owns both mounts. Only removal releases its references.
    try f.store.update {
        $0.containers[f.containerID]?.exitCode = 0
        $0.containers[f.containerID]?.finishedAt = "2026-01-01T00:00:00Z"
    }
    #expect(try await names(["dangling": ["0"]]) == used)
    let second = await f.gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=other",
            body: JSON.object([
                "Image": "alpine:3.22", "HostConfig": ["Binds": ["used:/also-used"]],
            ]).data()))
    try #require(second.status == 201)
    let otherID = try JSON.decode(second.body)["Id"].string
    let removed = await f.gateway.handle(try Request(method: "DELETE", uri: "/containers/" + f.containerID))
    try #require(removed.status == 204)
    #expect(try await names(["dangling": ["0"]]) == ["used"])
    let last = await f.gateway.handle(try Request(method: "DELETE", uri: "/containers/" + otherID))
    try #require(last.status == 204)
    #expect(try await names(["dangling": ["1"]]) == all)
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func volumeListDanglingDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let f = try await VolumeListFixture(directory)
    var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    env["DOCKER_CONFIG"] = directory + "/config"
    try privateDirectory(directory + "/config")
    let docker = try ProcessRunner(binary: executablePath("docker"), environment: env)
    let server = try await GatewayServer.start(gateway: f.gateway, socket: directory + "/docker.sock")
    do {
        let cases: [([String], [String]?)] = [
            (["dangling=true", "dangling=1"], ["idle"]), (["dangling=false", "label=team=test"], ["used"]),
            (["dangling=typo"], nil), (["dangling=0", "dangling=true"], nil),
        ]
        for (filters, expected) in cases {
            let args =
                ["--host", "unix://" + server.socket, "volume", "ls", "--quiet"] + filters.flatMap { ["--filter", $0] }
            let result = try await docker.run(args, timeout: .seconds(20))
            if let expected {
                try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
                #expect(
                    String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map(String.init) == expected)
            } else {
                #expect(result.code != 0)
                #expect(String(decoding: result.stderr, as: UTF8.self).contains("dangling"))
            }
        }
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

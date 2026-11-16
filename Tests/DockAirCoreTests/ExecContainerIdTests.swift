import Foundation
import Testing

@testable import DockAirCore

/// docker-java's exec create body, as Testcontainers for Java sends it: the path's container
/// repeated as `containerId`, and `null` for every field it leaves unset.
@Test func execCreateAcceptsDockerJavaContainerIdForTheSameContainer() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    var ids: [String: String] = [:]
    for name in ["web", "other"] {
        let created = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=\(name)",
                body: JSON.object(["Image": "alpine:3.22"]).data()))
        ids[name] = try JSON.decode(created.body)["Id"].string
        var native = try await runtime.container(name)
        native["status"]["state"] = "running"
        await runtime.replaceSnapshot(name, with: native)
    }
    let web = try #require(ids["web"])
    let other = try #require(ids["other"])
    func create(path: String, containerId: String) async throws -> Response {
        let body: JSON = [
            "containerId": .string(containerId), "AttachStdin": nil, "AttachStdout": true, "AttachStderr": true,
            "Tty": nil, "Privileged": nil, "User": nil, "Cmd": ["true"], "Env": nil, "WorkingDir": nil,
        ]
        return await gateway.handle(
            try Request(method: "POST", uri: "/v1.44/containers/\(path)/exec", body: body.data()))
    }
    let same = try await create(path: web, containerId: web)
    #expect(same.status == 201, "\(String(decoding: same.body, as: UTF8.self))")
    let id = try JSON.decode(same.body)["Id"].string
    #expect(await gateway.execs[id]?.request["containerId"] == .null)
    #expect(try await create(path: "web", containerId: web).status == 201)
    #expect(try await create(path: web, containerId: "web").status == 201)
    let mismatch = try await create(path: web, containerId: other)
    #expect(mismatch.status == 400)
    #expect(try await create(path: web, containerId: "missing").status == 400)
}

import Foundation
import Testing

@testable import DockAirCore

/// An exec create body that repeats the path's container, with `null` for every field the
/// client leaves unset: docker-java (Testcontainers for Java) sends it as `containerId` and
/// docker-py (Testcontainers for Python) as `Container`.
@Test(arguments: ["containerId", "Container"])
func execCreateAcceptsABodyCopyOfTheSameContainer(key: String) async throws {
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
    func create(path: String, copy: String) async throws -> Response {
        let body: JSON = [
            "AttachStdin": nil, "AttachStdout": true, "AttachStderr": true,
            "Tty": nil, "Privileged": nil, "User": nil, "Cmd": ["true"], "Env": nil, "WorkingDir": nil,
        ]
        var fields = body.object
        fields[key] = .string(copy)
        return await gateway.handle(
            try Request(method: "POST", uri: "/v1.44/containers/\(path)/exec", body: JSON.object(fields).data()))
    }
    let same = try await create(path: web, copy: web)
    #expect(same.status == 201, "\(String(decoding: same.body, as: UTF8.self))")
    let id = try JSON.decode(same.body)["Id"].string
    #expect(await gateway.execs[id]?.request[key] == .null)
    #expect(try await create(path: "web", copy: web).status == 201)
    #expect(try await create(path: web, copy: "web").status == 201)
    let mismatch = try await create(path: web, copy: other)
    #expect(mismatch.status == 400)
    #expect(String(decoding: mismatch.body, as: UTF8.self).contains("body \(key) must name"))
    #expect(try await create(path: web, copy: "missing").status == 400)
}

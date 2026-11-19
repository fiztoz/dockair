import CryptoKit
import Foundation
import Testing

@testable import DockAirCore

private struct CommitFixture: Sendable {
    let directory: String
    let store: Store
    let runtime: FixtureRuntime
    let gateway: Gateway

    func container(_ name: String, config: JSON = [:], state: String = "stopped") async throws -> ContainerRecord {
        var body: JSON = ["Image": "alpine:3.22"]
        for (key, value) in config.object { body[key] = value }
        let response = await gateway.handle(
            try Request(method: "POST", uri: "/containers/create?name=" + name, body: body.data()))
        try #require(response.status == 201, "\(String(decoding: response.body, as: UTF8.self))")
        let record = try store.container(name)
        var native = try await runtime.container(record.runtimeName)
        native["status"]["state"] = .string(state)
        await runtime.replaceSnapshot(record.runtimeName, with: native)
        return record
    }

    func commit(_ query: String, body: Data = Data()) async throws -> Response {
        await gateway.handle(try Request(method: "POST", uri: "/v1.45/commit?" + query, body: body))
    }

    /// Unpacks the OCI layout handed to the native loader.
    func layout(_ index: Int = 0) async throws -> (index: JSON, manifest: JSON, config: JSON, blobs: String) {
        let archive = try #require(await runtime.loadedImageArchives.dropFirst(index).first)
        let root = directory + "/layout-\(index)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let tar = root + ".tar"
        try archive.write(to: URL(fileURLWithPath: tar))
        _ = try await ProcessRunner(binary: "/usr/bin/tar").checked(["-xf", tar, "-C", root], timeout: .seconds(10))
        let blobs = root + "/blobs/sha256/"
        func blob(_ digest: String) throws -> JSON {
            try JSON.decode(Data(contentsOf: URL(fileURLWithPath: blobs + digest.dropFirst(7))))
        }
        let index = try JSON.decode(Data(contentsOf: URL(fileURLWithPath: root + "/index.json")))
        let manifest = try blob(index["manifests"].array[0]["digest"].string)
        return (index, manifest, try blob(manifest["config"]["digest"].string), blobs)
    }
}

private func withCommitFixture(_ body: (CommitFixture) async throws -> Void) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory + "/state")
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    await gateway.reconcile()
    do {
        try await body(CommitFixture(directory: directory, store: store, runtime: runtime, gateway: gateway))
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

private func sha256(_ data: Data) -> String {
    "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

@Test func commitMergeFollowsMobyCreateAndCommitRules() {
    let image: JSON = [
        "Cmd": ["sh"], "Env": ["PATH=/bin", "LANG=C"], "WorkingDir": "/home", "User": "app",
        "Labels": ["base": "1", "shared": "image"], "ExposedPorts": ["80/tcp": [:]], "StopSignal": "SIGQUIT",
    ]
    let user: JSON = [
        "Env": ["LANG=C.UTF-8", "EXTRA=1"], "Labels": ["shared": "user"], "ExposedPorts": ["443/tcp": [:]],
    ]
    let merged = mergeCommitConfig(user, image: image)
    #expect(merged["Env"] == ["LANG=C.UTF-8", "EXTRA=1", "PATH=/bin"])
    #expect(merged["Cmd"] == ["sh"])
    #expect(merged["Entrypoint"] == .null)
    #expect(merged["WorkingDir"] == "/home")
    #expect(merged["User"] == "app")
    #expect(merged["StopSignal"] == "SIGQUIT")
    #expect(merged["Labels"] == ["base": "1", "shared": "user"])
    #expect(merged["ExposedPorts"] == ["80/tcp": [:], "443/tcp": [:]])
    // A user entrypoint keeps the user's (possibly absent) command.
    let entry = mergeCommitConfig(["Entrypoint": ["/app"]], image: image)
    #expect(entry["Entrypoint"] == ["/app"])
    #expect(entry["Cmd"] == .null)
    // An explicit empty entrypoint clears the image entrypoint but inherits Cmd.
    let cleared = mergeCommitConfig(["Entrypoint": []], image: ["Entrypoint": ["/init"], "Cmd": ["serve"]])
    #expect(cleared["Entrypoint"] == [])
    #expect(cleared["Cmd"] == ["serve"])
    #expect(mergeCommitConfig(["Cmd": ["run"]], image: image)["Cmd"] == ["run"])
    let source: JSON = ["OnBuild": ["RUN source"]]
    let bodies: [JSON] = [[:], ["OnBuild": []], ["OnBuild": .null], ["OnBuild": ["RUN user"]]]
    for body in bodies {
        #expect(mergeCommitConfig(body, image: source).object["OnBuild"] == body.object["OnBuild"])
        let created = mergeCommitConfig([:], image: source)
        #expect(mergeCommitConfig(body, image: created).object["OnBuild"] == body.object["OnBuild"])
    }
}

@Test func commitChangesApplyTheDockerfileSubset() throws {
    let changed = try commitChanges(
        ["Env": ["A=old"], "WorkingDir": "/srv"],
        changes: [
            #"CMD ["serve", "--port", "80"]"#, "ENTRYPOINT /docker-entrypoint.sh",
            #"ENV A=new B="two words" C=x\ y"#, "env LEGACY value with spaces",
            #"LABEL org.example="quoted label" plain=1"#, "EXPOSE 80 53/udp", "VOLUME /data /cache",
            #"VOLUME ["/json"]"#, "WORKDIR app", "USER 1000:1000\nSTOPSIGNAL SIGTERM", "# comment",
        ])
    #expect(changed["Cmd"] == ["serve", "--port", "80"])
    #expect(changed["Entrypoint"] == ["/bin/sh", "-c", "/docker-entrypoint.sh"])
    #expect(changed["Env"] == ["A=new", "B=two words", "C=x y", "LEGACY=value with spaces"])
    #expect(changed["Labels"] == ["org.example": "quoted label", "plain": "1"])
    #expect(changed["ExposedPorts"] == ["80/tcp": [:], "53/udp": [:]])
    #expect(changed["Volumes"] == ["/data": [:], "/cache": [:], "/json": [:]])
    #expect(changed["WorkingDir"] == "/srv/app")
    #expect(changed["User"] == "1000:1000")
    #expect(changed["StopSignal"] == "SIGTERM")
    // ENTRYPOINT without an earlier CMD clears the inherited command.
    let entry = try commitChanges(["Cmd": ["old"]], changes: [#"ENTRYPOINT ["/app"]"#])
    #expect(entry["Entrypoint"] == ["/app"])
    #expect(entry["Cmd"] == .null)
}

@Test(arguments: [
    ("", "app", "/app"), ("/srv", "app", "/srv/app"), ("/srv", "../x/./y", "/x/y"), ("", "/a//b/", "/a/b"),
    ("/a", "/b/./c", "/b/c"), ("/a/", "b/", "/a/b"), ("", "..", "/"), ("/", "app", "/app"),
])
func commitWorkdirChangesFollowMobysNormalizeWorkdir(current: String, requested: String, expected: String) throws {
    let base: JSON = current.isEmpty ? [:] : ["WorkingDir": .string(current)]
    #expect(try commitChanges(base, changes: ["WORKDIR " + requested])["WorkingDir"].string == expected)
}

@Test func commitRelativeWorkdirChangeWithoutACurrentDirectoryIsRooted() async throws {
    try await withCommitFixture { f in
        _ = try await f.container("workdir")
        // An empty current directory used to produce "//app".
        #expect(try await f.commit("container=workdir&changes=WORKDIR%20app").status == 201)
        let (_, _, empty, _) = try await f.layout(0)
        #expect(empty["config"]["WorkingDir"] == "/app")
        // A body directory is the current one; `..` and a trailing slash are cleaned like filepath.Join.
        let body = Data(#"{"WorkingDir":"/srv"}"#.utf8)
        #expect(try await f.commit("container=workdir&changes=WORKDIR%20..%2Fapp%2Fcache%2F", body: body).status == 201)
        let (_, _, joined, _) = try await f.layout(1)
        #expect(joined["config"]["WorkingDir"] == "/app/cache")
        #expect(try await f.commit("container=workdir&changes=WORKDIR%20app%2F.", body: body).status == 201)
        let (_, _, nested, _) = try await f.layout(2)
        #expect(nested["config"]["WorkingDir"] == "/srv/app")
    }
}

@Test func commitOnBuildChangesPreserveOrderedTriggerText() throws {
    let changed = try commitChanges(
        ["OnBuild": ["RUN existing"]],
        changes: [
            #"ONBUILD RUN ["echo", "Hello world"]"#,
            "onbuild\tCoPy --from=builder\t\"/a b\" /dest",
            "ONBUILD RUN --mount=type=cache,target=/tmp echo 'hello'",
            "ONBUILD HEALTHCHECK NONE", "ONBUILD arbitrary-command --flag value",
        ])
    #expect(
        changed["OnBuild"] == [
            "RUN existing", #"RUN ["echo", "Hello world"]"#,
            "CoPy --from=builder\t\"/a b\" /dest",
            "RUN --mount=type=cache,target=/tmp echo 'hello'",
            "HEALTHCHECK NONE", "arbitrary-command --flag value",
        ])
    #expect(try commitChanges(["OnBuild": .null], changes: ["ONBUILD RUN true"])["OnBuild"] == ["RUN true"])
}

@Test func commitOnBuildHandlesCRLFAsInstructionBoundaries() throws {
    for newline in ["\n", "\r\n"] {
        let changed = try commitChanges(
            [:], changes: ["ONBUILD RUN first\(newline)ONBUILD COPY second /dst\(newline)"])
        #expect(changed["OnBuild"] == ["RUN first", "COPY second /dst"])
        for change in [
            "ONBUILD FROM\(newline)alpine", "ONBUILD ONBUILD\(newline)RUN x", "ONBUILD RUN x \\\(newline)continued",
        ] {
            do {
                _ = try commitChanges([:], changes: [change])
                Issue.record("expected CRLF/LF change to fail: \(String(reflecting: change))")
            } catch {
                #expect(runtimeError(error).status == 400)
            }
        }
    }
}

@Test(arguments: [
    ("RUN echo hi", 400), ("FROM alpine", 400), ("HEALTHCHECK NONE", 501),
    ("ONBUILD", 400), ("ONBUILD ONBUILD RUN x", 400), ("ONBUILD FROM alpine", 400),
    ("ONBUILD MAINTAINER someone", 400), ("ONBUILD --flag RUN x", 400),
    ("ONBUILD RUN echo foo \\\nbar", 400), ("ONBUILD RUN <<EOF\nhello\nEOF", 400),
    ("ONBUILD FROM\ralpine", 400), ("ONBUILD RUN echo\rx", 400),
    ("EXPOSE 70000", 400), ("EXPOSE 80/icmp", 400), ("VOLUME relative", 400), ("ENV =x", 400), ("CMD", 400),
    (#"ENV A="unterminated"#, 400),
])
func commitChangesRejectUnsupportedInstructions(change: String, status: Int) async throws {
    do {
        _ = try commitChanges([:], changes: [change])
        Issue.record("expected \(change) to fail")
    } catch {
        #expect(runtimeError(error).status == status)
    }
}

@Test func commitBuildsASquashedOCILayoutFromTheExportedRootfs() async throws {
    try await withCommitFixture { f in
        let record = try await f.container(
            "source", config: ["Env": ["MODE=dev"], "Labels": ["team": "blue"]], state: "running")
        await f.runtime.setImageLoadReferences(["example.com/app:v1"])
        let response = try await f.commit(
            "container=source&repo=example.com/app&tag=v1&comment=snapshot&author=Dev&pause=1"
                + "&changes=CMD%20%5B%22serve%22%5D&changes=ENV%20MODE%3Dprod",
            body: Data("null".utf8))
        #expect(response.status == 201, "\(String(decoding: response.body, as: UTF8.self))")
        #expect(try JSON.decode(response.body)["Id"] == "sha256:fixture")
        #expect(await f.runtime.exports == [record.runtimeName])
        let (index, manifest, config, blobs) = try await f.layout()
        let annotations = index["manifests"].array[0]["annotations"]
        #expect(annotations["org.opencontainers.image.ref.name"] == "example.com/app:v1")
        #expect(annotations["com.apple.containerization.image.name"] == "example.com/app:v1")
        #expect(index["manifests"].array[0]["platform"] == ["architecture": "arm64", "os": "linux"])
        let layer = try Data(
            contentsOf: URL(fileURLWithPath: blobs + manifest["layers"].array[0]["digest"].string.dropFirst(7)))
        #expect(layer == Data("fixture-rootfs-tar".utf8))
        #expect(manifest["layers"].array[0]["digest"].string == sha256(layer))
        #expect(manifest["layers"].array[0]["mediaType"] == "application/vnd.oci.image.layer.v1.tar")
        #expect(config["rootfs"]["diff_ids"] == [.string(sha256(layer))])
        #expect(config["author"] == "Dev")
        #expect(config["history"].array[0]["comment"] == "snapshot")
        // Fixture image: Cmd sh, PATH, 80/tcp, WorkingDir /home; container and changes on top.
        #expect(config["config"]["Cmd"] == ["serve"])
        #expect(config["config"]["Env"] == ["MODE=prod", "PATH=/bin:/usr/bin"])
        #expect(config["config"]["Labels"] == ["team": "blue"])
        #expect(config["config"]["ExposedPorts"] == ["80/tcp": [:]])
        #expect(config["config"]["WorkingDir"] == "/home")
        try await eventually {
            ((try? FileManager.default.contentsOfDirectory(atPath: f.directory + "/state")) ?? []).allSatisfy {
                !$0.hasPrefix("archive-")
            }
        }
    }
}

@Test func commitOnBuildRoundTripsThroughOCIConfig() async throws {
    try await withCommitFixture { f in
        await f.runtime.setCommitSourceTriggers(["RUN source-trigger"])
        _ = try await f.container("onbuild")
        let changes = [
            #"ONBUILD RUN ["echo", "Hello world"]"#, "ONBUILD\tCOPY --from=builder /src /dst",
            "ONBUILD HEALTHCHECK NONE",
        ]
        var components = URLComponents()
        components.queryItems =
            [URLQueryItem(name: "container", value: "onbuild")]
            + changes.map { URLQueryItem(name: "changes", value: $0) }
        let response = try await f.commit(
            try #require(components.percentEncodedQuery), body: Data(#"{"OnBuild":["RUN body-trigger"]}"#.utf8))
        #expect(response.status == 201, "\(String(decoding: response.body, as: UTF8.self))")
        let (_, _, config, _) = try await f.layout()
        #expect(
            config["config"]["OnBuild"] == [
                "RUN body-trigger", #"RUN ["echo", "Hello world"]"#, "COPY --from=builder /src /dst",
                "HEALTHCHECK NONE",
            ])
        #expect(await f.runtime.exports.count == 1)
        #expect(await f.runtime.loadedImageArchives.count == 1)
        // Neither merge inherits source triggers. Pure merge/parser tests cover
        // null/empty/body-only permutations without redundant tar subprocesses.
        let plainResponse = try await f.commit("container=onbuild")
        #expect(plainResponse.status == 201)
        let (_, _, plainConfig, _) = try await f.layout(1)
        #expect(plainConfig["config"].object["OnBuild"] == nil)
    }
}

@Test func commitWithoutRepositoryNamesADanglingDigestReference() async throws {
    try await withCommitFixture { f in
        _ = try await f.container(
            "plain",
            config: [
                "Labels": [
                    "image": "wrong", "name": "wrong", "comment": "wrong", "imageRef": "wrong", "imageID": "wrong",
                ]
            ])
        let response = try await f.commit("container=plain")
        #expect(response.status == 201)
        let (index, _, _, _) = try await f.layout()
        let name = index["manifests"].array[0]["annotations"]["org.opencontainers.image.ref.name"].string
        let committedID = try JSON.decode(response.body)["Id"]
        let commits = await f.gateway.eventHistory.events.filter { $0["Action"] == "commit" }
        #expect(
            commits.map { $0["Actor"]["Attributes"] } == [
                ["name": "plain", "image": "alpine:3.22", "comment": "", "imageRef": "", "imageID": committedID]
            ])
        #expect(name == untaggedCommitRepository + "@" + index["manifests"].array[0]["digest"].string)
        #expect(imageIsDangling(["configuration": ["name": .string(name)]]))
    }
}

@Test func commitValidatesBeforeExportingAndSurfacesNativeFailures() async throws {
    try await withCommitFixture { f in
        let unowned = try await f.container("unowned")
        var native = try await f.runtime.container(unowned.runtimeName)
        native["configuration"]["labels"]["io.dockair.id"] = "replaced"
        await f.runtime.replaceSnapshot(unowned.runtimeName, with: native)
        _ = try await f.container("stopping", state: "stopping")
        let failing = try await f.container("failing")
        await f.runtime.failDelete(failing.runtimeName)
        _ = try await f.container("ok")

        #expect(try await f.commit("").status == 400)
        #expect(try await f.commit("container=ok&squash=1").status == 400)
        #expect(try await f.commit("container=ok&repo=a&repo=b").status == 400)
        #expect(try await f.commit("container=ok&repo=Bad%20Name").status == 400)
        #expect(try await f.commit("container=ok&repo=app&tag=a/b").status == 400)
        #expect(try await f.commit("container=ok", body: Data("[1]".utf8)).status == 400)
        #expect(try await f.commit("container=ok", body: Data(#"{"MacAddress":"x"}"#.utf8)).status == 501)
        #expect(try await f.commit("container=ok&changes=RUN%20x").status == 400)
        for body in [#"{"OnBuild":"RUN x"}"#, #"{"OnBuild":["RUN x",1]}"#, #"{"OnBuild":{}}"#, #"{"OnBuild":true}"#] {
            #expect(try await f.commit("container=ok", body: Data(body.utf8)).status == 400)
        }
        for change in [
            "ONBUILD", "ONBUILD ONBUILD RUN x", "ONBUILD FROM alpine", "ONBUILD MAINTAINER x", "ONBUILD --flag RUN x",
            "ONBUILD RUN echo x \\\ncontinued", "ONBUILD RUN <<EOF\ntext\nEOF",
            "ONBUILD FROM\r\nalpine", "ONBUILD ONBUILD\r\nRUN x", "ONBUILD RUN x \\\r\ncontinued",
            "ONBUILD FROM\ralpine",
        ] {
            var query = URLComponents()
            query.queryItems = [
                URLQueryItem(name: "container", value: "ok"), URLQueryItem(name: "changes", value: change),
            ]
            #expect(try await f.commit(try #require(query.percentEncodedQuery)).status == 400)
        }
        #expect(await f.runtime.loadedImageArchives.isEmpty)
        #expect(try await f.commit("container=missing").status == 404)
        #expect(try await f.commit("container=unowned").status == 409)
        #expect(try await f.commit("container=stopping").status == 409)
        #expect(await f.runtime.exports.isEmpty)
        #expect(try await f.commit("container=failing").status == 502)
        await f.runtime.setImageLoadFailure()
        #expect(try await f.commit("container=ok").status == 502)
        #expect(await f.runtime.loadedImageArchives.count == 1)
        #expect(await f.gateway.eventHistory.events.filter { $0["Action"] == "commit" }.isEmpty)
    }
}

extension FixtureRuntime {
    fileprivate func setImageLoadReferences(_ references: [String]) { imageLoadReferences = references }
    fileprivate func setCommitSourceTriggers(_ triggers: [String]) {
        var variants = listedImages[0]["variants"].array
        variants[0]["config"]["config"]["OnBuild"] = .strings(triggers)
        listedImages[0]["variants"] = .array(variants)
    }
}

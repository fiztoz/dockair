import Foundation
import Testing

@testable import DockAirCore

@Test func podGatewayPreservesShortBindModeInInspectMount() throws {
    let row: JSON = [
        "id": .string(String(repeating: "a", count: 64)), "project": "example", "service": "app",
        "name": "example-app-1", "generation": .string(String(repeating: "c", count: 24)), "created": 1000,
        "state": "created",
        "mounts": [["Type": "bind", "Source": "/private/tmp", "Destination": "/workspace", "RW": false]],
        "engineConfig": ["HostConfig": ["Binds": ["/private/tmp:/workspace/:ro,delegated"]]],
    ]
    let member = try PodGatewayMember(row)
    #expect(member.record.mounts[0].docker["Mode"] == "ro,delegated")
    #expect(member.record.config["HostConfig"]["Binds"] == ["/private/tmp:/workspace/:ro,delegated"])
}

@Test func podGatewayDiscoveryThroughDockerRoutes() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let base = URL(fileURLWithPath: directory)
    let helper = base.appendingPathComponent("host.py")
    let podDir = base.appendingPathComponent("pods")
    let gateway = Gateway(store: store, runtime: runtime, podHostPath: helper.path)
    let fixture = ContainerSizeFixture(store: store, runtime: runtime, gateway: gateway)
    let stock = try await fixture.create("ordinary")
    try FileManager.default.createDirectory(at: podDir, withIntermediateDirectories: false)
    let appID = String(repeating: "a", count: 64)
    let dbID = String(repeating: "b", count: 64)
    var app: JSON = [
        "id": .string(appID), "project": "example", "service": "app", "name": "example-app-1",
        "generation": .string(String(repeating: "c", count: 24)), "created": 1000,
        "image": "python:3.12-alpine", "imageID": "sha256:ab", "state": "running", "restartCount": 0,
        "labels": ["com.docker.compose.project": "example", "com.docker.compose.service": "app"],
        "command": ["sleep", "infinity"], "networkMode": .string("container:" + dbID),
        "mounts": [["Type": "bind", "Source": "/opt/src", "Destination": "/workspace", "RW": true]],
    ]
    var db = app
    db["id"] = .string(dbID)
    db["service"] = "db"
    db["name"] = "example-db-1"
    db["created"] = 999
    db["state"] = "exited"
    db["exitCode"] = 37
    db["networkMode"] = "none"
    db["labels"]["com.docker.compose.service"] = "db"
    try JSON.array([app, db]).data().write(to: base.appendingPathComponent("compact.json"))
    app["environment"] = ["PASSWORD=only-for-inspect"]
    app["workingDir"] = "/workspace"
    app["user"] = "1000:1000"
    app["restart"] = "no"
    app["entrypoint"] = []
    app["args"] = app["command"]
    try JSON.array([app, db]).data().write(to: base.appendingPathComponent("details.json"))
    let script = """
        import base64,json,pathlib,sys
        root=pathlib.Path(__file__).parent
        if sys.argv[1] == "logs":
            assert sys.argv[4:] == ["--service","app","--generation","c"*24,"--docker-stream"]
            def frame(stream, data):
                length=len(data).to_bytes(4, "big")
                return bytes([stream,0,0,0])+length+data+length
            journal=frame(1,b"old\\n")+frame(2,bytes([0,255,10]))+frame(1,b"last")
            print(json.dumps({"journal":base64.b64encode(journal).decode(), "dropped":0}))
            sys.exit()
        assert sys.argv[1:3] == ['inventory', '--state-dir']
        assert pathlib.Path(sys.argv[3]).samefile(root / 'pods')
        print((root / ('details.json' if '--details' in sys.argv else 'compact.json')).read_text())
        """
    try script.write(to: helper, atomically: true, encoding: .utf8)

    let list = try await fixture.get(
        #"/v1.45/containers/json?filters={"label":["com.docker.compose.project=example"]}"#)
    #expect(list.array.count == 1 && list.array[0]["Id"].string == appID)
    let summary = list.array[0]
    #expect(summary["Names"] == ["/example-app-1"] && summary["State"] == "running")
    #expect(summary["Config"] == .null && summary["Env"] == .null && summary["Command"] == "sleep infinity")
    #expect(summary["NetworkSettings"]["Networks"] == [:])
    let byMount = try await fixture.get(
        #"/containers/json?filters={"volume":["/workspace"],"name":["^example-app-1$"]}"#)
    #expect(byMount.array.map { $0["Id"].string } == [appID])
    let byExit = try await fixture.get(#"/containers/json?all=1&filters={"exited":["37"]}"#)
    #expect(byExit.array.map { $0["Id"].string } == [dbID])
    let mixed = try await fixture.get("/containers/json?all=1&limit=2&since=example-db-1")
    #expect(mixed.array.map { $0["Id"].string } == [stock.id, appID])
    for ref in [appID, String(appID.prefix(12)), "example-app-1"] {
        let inspect = try await fixture.get("/containers/" + ref + "/json?size=1")
        #expect(inspect["Id"].string == appID && inspect["State"]["Running"] == true)
        #expect(inspect["Config"]["Env"] == ["PASSWORD=only-for-inspect"] && inspect["Config"]["User"] == "1000:1000")
        #expect(inspect["Config"]["WorkingDir"] == "/workspace" && inspect["Config"]["Cmd"] == ["sleep", "infinity"])
        #expect(inspect["Args"] == ["infinity"] && inspect["Path"] == "sleep" && inspect["SizeRw"] == 0)
        #expect(inspect["HostConfig"]["NetworkMode"].string == "container:" + dbID)
    }
    #expect(try await fixture.get("/containers/ordinary/json")["Id"].string == stock.id)
    let info = try await fixture.get("/info")
    #expect(info["Containers"] == 3 && info["ContainersRunning"] == 1 && info["ContainersStopped"] == 2)
    let duplicate = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=example-app-1",
            body: JSON.object(["Image": "alpine:3.22"]).data()))
    #expect(duplicate.status == 409)
    let deletion = await gateway.handle(try Request(method: "DELETE", uri: "/containers/" + appID + "?force=1"))
    #expect(deletion.status == 501)
    #expect(await runtime.deleteAttempts.isEmpty)
    #expect(await runtime.containerSizeQueries.isEmpty)
    #expect(Set(store.snapshot().containers.keys) == Set([stock.id]))
    var colliding = stock
    colliding.id = "aaaa" + String(repeating: "d", count: 60)
    colliding.name = "colliding"
    let samePrefix = colliding
    try store.update { $0.containers[samePrefix.id] = samePrefix }
    for method in ["DELETE", "POST"] {
        let uri = method == "DELETE" ? "/containers/aaaa?force=1" : "/containers/aaaa/stop"
        let ambiguous = await gateway.handle(try Request(method: method, uri: uri))
        #expect(ambiguous.status == 409)
    }
    #expect(await runtime.deleteAttempts.isEmpty)
    #expect(await runtime.stopCalls.isEmpty)
    try store.update { $0.containers.removeValue(forKey: samePrefix.id) }
    let follow = await gateway.handle(
        try Request(method: "GET", uri: "/containers/" + appID + "/logs?stdout=1&follow=1"))
    #expect(follow.status == 501)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/test.sock")
    do {
        let errors = Data([2, 0, 0, 0, 0, 0, 0, 3, 0, 255, 10])
        let last = Data([1, 0, 0, 0, 0, 0, 0, 4]) + Data("last".utf8)
        for (options, expected) in [
            ("stdout=1&stderr=1&tail=2", errors + last), ("stderr=1&tail=2", errors), ("stdout=1&tail=0", Data()),
        ] {
            let bytes = try await ProcessRunner(binary: "/usr/bin/curl").checked([
                "--fail", "--silent", "--unix-socket", server.socket,
                "http://localhost/v1.45/containers/example-app-1/logs?" + options,
            ])
            #expect(bytes == expected, "\(options)")
        }
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

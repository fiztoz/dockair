import Foundation
import Testing

@testable import DockAirCore

@Test func podGatewayProjectsNetworkEndpointsBindingsAndOwnershipThroughDockerRoutes() async throws {
    let directory = URL(fileURLWithPath: try temporaryDirectory())
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try Store(directory: directory.path)
    let runtime = FixtureRuntime()
    let helper = directory.appendingPathComponent("host.py")
    let gateway = Gateway(store: store, runtime: runtime, podHostPath: helper.path)
    let fixture = ContainerSizeFixture(store: store, runtime: runtime, gateway: gateway)
    let stock = try await fixture.create("stock-container")
    let initialNetworks = try await runtime.networks()
    let project = "networktest"
    func member(_ service: String, _ digit: Character, networkMode: String) -> JSON {
        [
            "id": .string(String(repeating: digit, count: 64)), "project": .string(project),
            "service": .string(service),
            "name": .string("\(project)-\(service)-1"), "generation": .string(String(repeating: "0", count: 24)),
            "created": 1000, "image": "local:latest", "imageID": "sha256:ab", "state": "running",
            "labels": ["com.docker.compose.project": .string(project), "com.docker.compose.service": .string(service)],
            "restartCount": 0, "command": ["server"], "networkMode": .string(networkMode),
        ]
    }
    func endpoint(
        _ name: String, _ key: String, _ digit: Character, _ endpointDigit: Character, _ subnet: String,
        _ suffix: Int, aliases: [String]
    ) -> JSON {
        [
            "name": .string(name), "key": .string(key), "id": .string(String(repeating: digit, count: 64)),
            "endpointID": .string(String(repeating: endpointDigit, count: 64)), "gateway": .string(subnet + ".1"),
            "address": .string(subnet + "." + String(suffix)), "prefixLength": 24, "subnet": .string(subnet + ".0/24"),
            "aliases": .strings(aliases),
        ]
    }
    let front = endpoint("microservices", "servicenet", "e", "1", "192.168.40", 2, aliases: ["api", "words"])
    let back = endpoint("networktest_dbnet", "dbnet", "f", "2", "192.168.41", 2, aliases: ["words"])
    let database = endpoint("networktest_dbnet", "dbnet", "f", "3", "192.168.41", 3, aliases: ["db"])
    var words = member("words", "a", networkMode: "microservices")
    words["exposedPorts"] = ["8080/tcp", "9090/tcp"]
    words["publishedPorts"] = [["target": 8080, "published": 49175, "protocol": "tcp", "hostIP": "0.0.0.0"]]
    words["endpoints"] = .array([front, back])
    var db = member("db", "b", networkMode: "networktest_dbnet")
    db["exposedPorts"] = ["5432/tcp"]
    db["endpoints"] = .array([database])
    var mydb = member("mydb", "c", networkMode: "container:" + db["id"].string)
    mydb["exposedPorts"] = ["3306/tcp"]

    try FileManager.default.createDirectory(
        at: directory.appendingPathComponent("pods"), withIntermediateDirectories: false)
    try JSON.array([words, db, mydb]).data().write(to: directory.appendingPathComponent("rows.json"))
    let script = """
        import pathlib, sys
        assert sys.argv[1:3] == ["inventory", "--state-dir"]
        print(pathlib.Path(__file__).with_name("rows.json").read_text())
        """
    try script.write(to: helper, atomically: true, encoding: .utf8)
    func list(_ path: String, _ filters: JSON) async throws -> [JSON] {
        let query = String(decoding: try filters.data(), as: UTF8.self).addingPercentEncoding(
            withAllowedCharacters: .alphanumerics)!
        return try await fixture.get(path + "?filters=" + query).array
    }
    let selected = try await list("/containers/json", ["label": ["com.docker.compose.project=networktest"]])
    #expect(Set(selected.map { $0["Id"].string }) == [words["id"].string, db["id"].string, mydb["id"].string])
    let summary = try #require(selected.first { $0["Id"] == words["id"] })
    #expect(
        summary["Ports"] == [
            ["PrivatePort": 8080, "Type": "tcp", "IP": "0.0.0.0", "PublicPort": 49175],
            ["PrivatePort": 9090, "Type": "tcp"],
        ])
    let inspect = try await fixture.get("/containers/networktest-words-1/json")
    #expect(inspect["NetworkSettings"]["Networks"] == summary["NetworkSettings"]["Networks"])
    let endpoints = inspect["NetworkSettings"]["Networks"]
    #expect(Set(endpoints.object.keys) == ["microservices", "networktest_dbnet"])
    #expect(endpoints["microservices"]["NetworkID"] == front["id"])
    #expect(endpoints["microservices"]["EndpointID"] == front["endpointID"])
    #expect(endpoints["microservices"]["IPAddress"] == front["address"])
    #expect(
        endpoints["microservices"]["Gateway"] == front["gateway"] && endpoints["microservices"]["IPPrefixLen"] == 24)
    #expect(
        endpoints["microservices"]["Aliases"] == front["aliases"]
            && endpoints["networktest_dbnet"]["Aliases"] == back["aliases"])
    #expect(
        inspect["NetworkSettings"]["Ports"] == [
            "8080/tcp": [["HostIp": "0.0.0.0", "HostPort": "49175"]], "9090/tcp": nil,
        ])
    let follower = try await fixture.get("/containers/" + mydb["id"].string + "/json")
    #expect(follower["HostConfig"]["NetworkMode"] == .string("container:" + db["id"].string))
    #expect(follower["NetworkSettings"]["Networks"] == [:] && follower["NetworkSettings"]["Ports"] == [:])
    #expect(follower["Config"]["ExposedPorts"] == ["3306/tcp": [:]])
    #expect(selected.first { $0["Id"] == mydb["id"] }?["Ports"] == [])

    let portCases: [(JSON, Set<String>)] = [
        (["publish": ["49175"]], ["words"]), (["publish": ["8080"]], []), (["expose": ["8080"]], ["words"]),
        (["expose": ["9090"]], ["words"]), (["expose": ["5432"]], ["db"]), (["expose": ["3306"]], []),
        (["network": ["microservices"]], ["words"]), (["network": ["ffff"]], ["words", "db"]),
    ]
    for (filters, expected) in portCases {
        let rows = try await list("/containers/json", filters)
        #expect(Set(rows.map { $0["Labels"]["com.docker.compose.service"].string }) == expected, "\(filters)")
    }
    let networks = try await list(
        "/networks", ["label": ["com.docker.compose.project=networktest"], "dangling": ["false"]])
    #expect(Set(networks.map { $0["Id"].string }) == [front["id"].string, back["id"].string])
    let frontend = try await list("/networks", ["label": ["com.docker.compose.network=servicenet"]])
    #expect(frontend.map { $0["Name"].string } == ["microservices"])
    let net = try await fixture.get("/networks/ffff")
    #expect(net["Id"] == back["id"] && net["Name"] == back["name"])
    #expect(net["IPAM"]["Config"] == [["Subnet": "192.168.41.0/24", "Gateway": "192.168.41.1"]])
    #expect(Set(net["Containers"].object.keys) == [words["id"].string, db["id"].string])
    #expect(net["Containers"][db["id"].string]["IPv4Address"] == "192.168.41.3/24")
    #expect(net["Containers"][words["id"].string]["EndpointID"] == back["endpointID"])
    #expect(net["Containers"][db["id"].string]["EndpointID"] == database["endpointID"])
    #expect(try await fixture.get("/networks/microservices")["Id"] == front["id"])
    let mutations: [(String, String, JSON)] = [
        ("POST", "/networks/create", ["Name": "microservices"]),
        ("POST", "/networks/ffff/connect", ["Container": .string(stock.id)]),
        ("DELETE", "/networks/microservices", [:]),
        (
            "POST", "/containers/create?name=wrong-net",
            ["Image": "alpine:3.22", "HostConfig": ["NetworkMode": "microservices"]]
        ),
        (
            "POST", "/containers/create?name=wrong-endpoint",
            ["Image": "alpine:3.22", "NetworkingConfig": ["EndpointsConfig": .object([back["id"].string: [:]])]]
        ),
    ]
    for (method, uri, body) in mutations {
        let response = await gateway.handle(try Request(method: method, uri: uri, body: body.data()))
        #expect(response.status == 409, "\(method) \(uri) returned \(response.status)")
    }
    #expect(store.snapshot().networks.isEmpty)
    #expect(Set(store.snapshot().containers.keys) == [stock.id])
    #expect(try await runtime.networks() == initialNetworks)
}

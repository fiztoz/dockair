import Foundation
import Testing

@testable import DockAirCore

@Test func enginePodResourcesRetainCreationIdentityAndEnforceRemovalOwnership() async throws {
    let directory = URL(fileURLWithPath: try temporaryDirectory())
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try Store(directory: directory.path)
    let runtime = FixtureRuntime()
    let helper = directory.appendingPathComponent("host.py")
    let script = """
        import pathlib,sys
        root = pathlib.Path(__file__).parent
        if sys.argv[1] == "inventory":
            print((root / "inventory.json").read_text())
        else:
            assert sys.argv[1:3] == ["remove-volume", "--state-dir"]
            assert pathlib.Path(sys.argv[3]).resolve() == (root / "pods" / "cold").resolve()
            assert sys.argv[4:] == ["--volume", "cold_data"]
            sys.exit(1 if (root / "refuse").exists() else 0)
        """
    try script.write(to: helper, atomically: true, encoding: .utf8)
    let live = directory.appendingPathComponent("inventory.json")
    try JSON.array([]).data().write(to: live)
    let project = Gateway(store: store, runtime: runtime, podHostPath: helper.path, enginePodProject: "cold")
    let stock = Gateway(store: store, runtime: runtime, podHostPath: helper.path)
    func route(_ gateway: Gateway, _ method: String, _ path: String, _ body: JSON? = nil, status: Int = 200)
        async throws -> JSON
    {
        let request = try Request(method: method, uri: path, body: body?.data() ?? Data())
        let result = await gateway.handle(request)
        try #require(
            result.status == status,
            "\(method) \(path) returned \(result.status) \(String(decoding: result.body, as: UTF8.self))")
        return result.body.isEmpty ? .null : try JSON.decode(result.body)
    }
    let networkLabels: JSON = [
        "com.docker.compose.project": "cold", "com.docker.compose.network": "frontend",
        "com.docker.compose.config-hash": "fixture-hash", "team": "app",
    ]
    let volumeLabels: JSON = ["com.docker.compose.project": "cold", "com.docker.compose.volume": "data", "team": "db"]
    let netSpec: JSON = ["Name": "renamed-network", "Driver": "bridge", "EnableIPv4": true, "Labels": networkLabels]
    let volSpec: JSON = ["Name": "cold_data", "Driver": "local", "Labels": volumeLabels]
    let nativeBefore = try await runtime.networks()
    let result = try await route(project, "POST", "/networks/create", netSpec, status: 201)
    let id = result["Id"].string
    #expect(id.count == 64)
    #expect(try await runtime.networks() == nativeBefore)
    _ = try await route(project, "POST", "/networks/create", netSpec, status: 409)
    _ = try await route(stock, "POST", "/networks/create", ["Name": "renamed-network"], status: 409)
    var unsupportedSpec = netSpec
    unsupportedSpec["Internal"] = true
    _ = try await route(project, "POST", "/networks/create", unsupportedSpec, status: 501)
    let before = try await route(project, "GET", "/networks/" + id)
    #expect(before["Labels"] == networkLabels && before["IPAM"]["Config"] == [] && before["Containers"] == [:])
    let dangling = try await route(project, "GET", #"/networks?filters={"dangling":["true"]}"#)
    #expect(dangling.array.map { $0["Id"].string } == [id])
    _ = try await route(stock, "DELETE", "/networks/" + id, status: 409)

    let cid = String(repeating: "a", count: 64)
    let endpoint: JSON = [
        "id": .string(id), "key": "frontend", "name": "renamed-network", "address": "192.168.103.2",
        "gateway": "192.168.103.1", "subnet": "192.168.103.0/24", "prefixLength": 24,
        "aliases": ["app"], "endpointID": .string(String(repeating: "d", count: 64)),
    ]
    let row: JSON = [
        "id": .string(cid), "project": "cold", "service": "app", "name": "cold-app-1", "created": 255,
        "generation": .string(String(repeating: "e", count: 24)), "image": "test", "state": "running",
        "endpoints": [endpoint],
    ]
    try FileManager.default.createDirectory(
        at: directory.appendingPathComponent("pods"), withIntermediateDirectories: false)
    try JSON.array([row]).data().write(to: live)
    let filtered = try await route(
        project, "GET", #"/networks?filters={"label":["com.docker.compose.network=frontend","team=app"]}"#)
    #expect(filtered.array.count == 1)
    let merged = try await route(project, "GET", "/networks/renamed-network")
    #expect(merged["Id"] == result["Id"] && merged["Created"] == before["Created"] && merged["Labels"] == networkLabels)
    #expect(merged["Containers"][cid]["IPv4Address"] == "192.168.103.2/24")
    #expect(merged["IPAM"]["Config"] == [["Subnet": "192.168.103.0/24", "Gateway": "192.168.103.1"]])
    _ = try await route(project, "DELETE", "/networks/" + id, status: 409)
    try JSON.array([]).data().write(to: live)

    let volume = try await route(project, "POST", "/volumes/create", volSpec, status: 201)
    let persisted = try JSONDecoder().decode(
        Snapshot.self, from: Data(contentsOf: directory.appendingPathComponent("state.json")))
    #expect(persisted.enginePodNetworks[id]?["Labels"] == networkLabels)
    #expect(persisted.enginePodVolumes["cold_data"] == volume)
    #expect(volume["Mountpoint"].string == store.directory + "/pods/cold/volumes/cold_data.ext4")
    #expect(try await route(project, "POST", "/volumes/create", volSpec, status: 201) == volume)
    #expect(try await route(project, "GET", "/volumes/cold_data") == volume)
    #expect(try await route(project, "GET", #"/volumes?filters={"label":["team=db"]}"#)["Volumes"] == [volume])
    _ = try await route(stock, "POST", "/volumes/create", ["Name": "cold_data"], status: 409)
    _ = try await route(stock, "DELETE", "/volumes/cold_data", status: 409)
    #expect(throws: APIError.self) { try store.createVolume(name: "COLD_DATA") }
    let receipt: JSON = [
        "project": "cold", "service": "app",
        "member": [
            "networkAttachments": [["name": "renamed-network"]], "mounts": [["type": "volume", "source": "cold_data"]],
        ],
    ]
    try store.update { $0.enginePodContainers[cid] = receipt }
    #expect(await project.enginePodNetworkInUse(before, snapshot: store.snapshot()))
    _ = try await route(project, "DELETE", "/volumes/cold_data?force=1", status: 409)
    let used = try await route(project, "GET", #"/volumes?filters={"dangling":["false"]}"#)
    #expect(used["Volumes"] == [volume])
    try store.update { $0.enginePodContainers.removeValue(forKey: cid) }
    #expect(try await route(project, "POST", "/volumes/prune")["VolumesDeleted"] == [])
    _ = try await route(project, "DELETE", "/networks/" + id, status: 204)
    _ = try await route(project, "GET", "/networks/renamed-network", status: 404)
    let refusal = directory.appendingPathComponent("refuse")
    try Data().write(to: refusal)
    _ = try await route(project, "DELETE", "/volumes/cold_data", status: 409)
    #expect(store.snapshot().enginePodVolumes["cold_data"]?["DockAirDeleting"] == true)
    _ = try await route(project, "POST", "/volumes/create", volSpec, status: 409)
    try FileManager.default.removeItem(at: refusal)
    _ = try await route(project, "DELETE", "/volumes/cold_data", status: 204)
    _ = try await route(project, "GET", "/volumes/cold_data", status: 404)
    let oldProject = directory.appendingPathComponent("pods/cold")
    try FileManager.default.createDirectory(at: oldProject, withIntermediateDirectories: true)
    try JSON.object(["cold_old": ["stage": ".private"]]).data().write(
        to: oldProject.appendingPathComponent("volumes.json"))
    let unclaimed: JSON = [
        "Name": "cold_old", "Labels": ["com.docker.compose.project": "cold", "com.docker.compose.volume": "old"],
    ]
    _ = try await route(project, "POST", "/volumes/create", unclaimed, status: 409)
    let foreign: JSON = ["Name": "stock-only", "Labels": ["com.docker.compose.project": "another"]]
    _ = try await route(project, "POST", "/volumes/create", foreign, status: 201)
    #expect(store.snapshot().volumes["stock-only"] != nil)
    _ = try await route(project, "DELETE", "/volumes/stock-only", status: 204)
    #expect(store.snapshot().enginePodNetworks.isEmpty && store.snapshot().enginePodVolumes.isEmpty)
    #expect(store.snapshot().networks.isEmpty && store.snapshot().volumes.isEmpty)
    #expect(try await runtime.networks() == nativeBefore)
}

import Foundation
import Testing

@testable import DockAirCore

private struct EnginePodLifecycleFixture {
    let directory: URL
    let runtime = FixtureRuntime()
    let gateway: Gateway

    static let imageID = "sha256:" + String(repeating: "a", count: 64)

    init(directory existingDirectory: URL? = nil) async throws {
        directory = try existingDirectory ?? URL(fileURLWithPath: temporaryDirectory())
        let store = try Store(directory: directory.path)
        let host = directory.appendingPathComponent("host.py")
        try Self.hostSource.write(to: host, atomically: true, encoding: .utf8)
        gateway = Gateway(store: store, runtime: runtime, podHostPath: host.path, enginePodProject: "cold")
        var image = fixtureImage
        image["configuration"]["descriptor"]["digest"] = .string(Self.imageID)
        await runtime.setImageLookupOverrides(["alpine:3.22": image])
    }

    func request(_ method: String, _ path: String, _ body: JSON? = nil, status: Int = 200) async throws -> JSON {
        let request = try Request(method: method, uri: "/v1.45" + path, body: body?.data() ?? Data())
        let response = await gateway.handle(request)
        try #require(
            response.status == status,
            "\(method) \(path) returned \(response.status) \(String(decoding: response.body, as: UTF8.self))")
        return response.body.isEmpty ? .null : try JSON.decode(response.body)
    }

    let network: JSON = [
        "Name": "cold_back", "Driver": "bridge",
        "Labels": ["com.docker.compose.project": "cold", "com.docker.compose.network": "back"],
    ]
    let volume: JSON = [
        "Name": "cold_data", "Driver": "local",
        "Labels": ["com.docker.compose.project": "cold", "com.docker.compose.volume": "data"],
    ]

    func create(
        _ service: String, networkID: String, owner: String? = nil, mounts: [JSON]? = nil, name: String? = nil,
        replacementLabel: String? = nil, networkName: String = "cold_back", status: Int = 201
    ) async throws -> String {
        var body: JSON = [
            "Image": "alpine:3.22", "Cmd": ["sleep", "3600"],
            "Labels": [
                "com.docker.compose.project": "cold", "com.docker.compose.service": .string(service),
                "com.docker.compose.container-number": "1", "com.docker.compose.oneoff": "False",
                "com.docker.compose.config-hash": .string(String(repeating: "c", count: 64)),
            ],
        ]
        if let replacementLabel { body["Labels"]["com.docker.compose.replace"] = .string(replacementLabel) }
        if let owner {
            body["HostConfig"] = ["NetworkMode": .string("container:" + owner)]
        } else {
            body["ExposedPorts"] = ["8080/tcp": [:]]
            body["HostConfig"] = [
                "NetworkMode": .string(networkName),
                "PortBindings": ["8080/tcp": [["HostIp": "127.0.0.1", "HostPort": ""]]],
                "Mounts": [["Type": "volume", "Source": "cold_data", "Target": "/data"]],
            ]
            body["NetworkingConfig"] = [
                "EndpointsConfig": .object([
                    networkName: [
                        "NetworkID": .string(networkID),
                        "Aliases": [.string("cold-" + service + "-1"), .string(service)],
                    ]
                ])
            ]
        }
        if let mounts { body["HostConfig"]["Mounts"] = .array(mounts) }
        let container = name ?? "cold-" + service + "-1"
        return try await request("POST", "/containers/create?name=" + container, body, status: status)["Id"].string
    }

    func createGroup() async throws -> (network: String, owner: String, follower: String) {
        let id = try await request("POST", "/networks/create", network, status: 201)["Id"].string
        _ = try await request("POST", "/volumes/create", volume, status: 201)
        let owner = try await create("db", networkID: id)
        let follower = try await create("side", networkID: id, owner: owner)
        try #require(id.count == 64 && owner.count == 64 && follower.count == 64 && owner != follower)
        return (id, owner, follower)
    }

    func runningGroup() async throws -> (network: String, owner: String, follower: String) {
        let ids = try await createGroup()
        for id in [ids.owner, ids.follower] {
            _ = try await request("POST", "/containers/" + id + "/start", status: 204)
        }
        return ids
    }

    func composeReplacement(_ ids: (network: String, owner: String, follower: String)) async throws -> String {
        let name = String(ids.follower.prefix(12)) + "_cold-side-1"
        return try await create(
            "side", networkID: ids.network, owner: ids.owner, name: name, replacementLabel: "side-1")
    }

    // The discovery reply deliberately has no running containers. Lifecycle decisions must obtain
    // authoritative, identity-checked status from the host even when discovery sees an empty list.
    static let hostSource = """
        import argparse, json, pathlib, re, sys

        action, _, directory, *args = sys.argv[1:]
        state = pathlib.Path(directory)
        root = pathlib.Path(__file__).parent
        plan = root / "plan.json"
        states = root / "states.json"
        receipt = state / "state.json"
        added = root / "added.json"
        removed = root / "removed.json"
        def view(definition, members):
            dynamic = json.loads(added.read_text()) if added.exists() else {}
            owners = [m["name"] for m in definition["members"] if m["name"] == m["namespaceOwner"]]
            followers = [s for s in dynamic if s not in owners]
            eligible = [s for s in owners if not any(m["namespaceOwner"] == s and m["name"] != s for m in definition["members"])]
            return {"state": "running", "generation": json.loads(receipt.read_text())["generation"],
                    "engineContainerIDs": {k: v["id"] for k, v in definition["engineContainerIDs"].items()},
                    "engineNetworkIDs": definition["engineNetworkIDs"],
                    "projectNetworkKeys": definition["projectNetworkKeys"],
                    "replaceableOwners": eligible if not (root / "no-owner-replacement").exists() else [],
                    "replaceableOwnerGroups": {s: sorted(m["name"] for m in definition["members"]
                        if m["namespaceOwner"] == s and m["name"] != s) for s in owners if s not in eligible},
                    "supportsOwnerEnrollment": not (root / "no-owner-support").exists(),
                    "liveBindOwners": owners if (root / "live-binds").exists() else [],
                    "addedOwners": [s for s in dynamic if s in owners],
                    "enrollableOwners": owners, "addedFollowers": followers,
                    "replaceableFollowers": ["side", *followers], "members": {k: {"state": v} for k, v in members.items()}}
        if action == "inventory":
            assert state.resolve() == (root / "pods").resolve()
            print("[]")
            sys.exit(0)
        assert state.resolve() == (root / "pods" / "cold").resolve()
        if action in ("prepare-engine-image", "release-engine-image"):
            parser = argparse.ArgumentParser()
            for flag in ("service", "engine-id", "image", "image-id"):
                parser.add_argument("--" + flag, required=True)
            options = parser.parse_args(args)
            assert re.fullmatch(r"[a-z]+", options.service) and re.fullmatch(r"[0-9a-f]{64}", options.engine_id)
            assert options.image == "alpine:3.22" and re.fullmatch(r"sha256:[0-9a-f]{64}", options.image_id)
            pin = root / ("pin-" + options.engine_id)
            if action == "prepare-engine-image":
                if pin.exists():
                    assert pin.read_text() == options.image_id
                pin.write_text(options.image_id)
                state.mkdir(parents=True, exist_ok=True)
                print(json.dumps({"imageID": options.image_id, "manifest": "sha256:" + "b" * 64}))
            else:
                refused = root / "refused-release"
                assert not refused.exists() or refused.read_text() != options.engine_id
                if pin.exists():
                    assert pin.read_text() == options.image_id
                    pin.unlink()
                print("{}")
            sys.exit(0)
        if action == "remove-volume":
            assert args == ["--volume", "cold_data"]
            print("{}")
            sys.exit(0)
        if action == "status" and not plan.exists():
            print('{"state":"stopped"}')
            sys.exit(0)
        if action == "up":
            assert not plan.exists()
            definition = json.load(sys.stdin)
            plan.write_text(json.dumps(definition))
            states.write_text(json.dumps({m["name"]: "created" for m in definition["members"]}))
            state.mkdir(parents=True, exist_ok=True)
            receipt.write_text(json.dumps({"generation": "a" * 24}))
        else:
            definition = json.loads(plan.read_text())
            members = json.loads(states.read_text())
            if action == "status":
                assert not (root / "unreachable").exists()
                if args:
                    assert args == ["--service", args[1], "--engine-id", definition["engineContainerIDs"][args[1]]["id"]]
                print(json.dumps(view(definition, members)))
                sys.exit(0)
            if action in ("add-follower", "remove-follower", "add-owner", "remove-owner"):
                parser = argparse.ArgumentParser()
                independent = action.endswith("-owner")
                for flag in ["service", "engine-id", "generation"] + ([] if independent else ["owner-engine-id"]):
                    parser.add_argument("--" + flag, required=True)
                options = parser.parse_args(args)
                service, cid = options.service, options.engine_id
                assert options.generation == "a" * 24
                dynamic = json.loads(added.read_text()) if added.exists() else {}
                retired = json.loads(removed.read_text()) if removed.exists() else {}
                state_rows = json.loads((root / "state.json").read_text())["EnginePodContainers"]
                row = state_rows[cid]
                if independent:
                    assert row["enrollment"] == {"generation": options.generation, "kind": "owner"}
                else:
                    assert options.owner_engine_id == definition["engineContainerIDs"][row["member"]["namespaceOwner"]]["id"]
                    assert row["enrollment"] == {"generation": options.generation, "ownerID": options.owner_engine_id}
                assert row["pinned"] is True
                if action.startswith("add-"):
                    assert service not in members and (root / ("pin-" + cid)).is_file()
                    expanded = json.load(sys.stdin)
                    assert {k: v for k, v in expanded["engineContainerIDs"].items() if k != service} == definition["engineContainerIDs"]
                    assert expanded["engineContainerIDs"][service]["id"] == cid
                    members[service], dynamic[service] = "created", cid
                    definition = expanded
                else:
                    assert row["removingFollower"] is True
                    if service in dynamic:
                        assert dynamic[service] == cid and members[service] != "running"
                        definition["members"] = [m for m in definition["members"] if m["name"] != service]
                        del definition["engineContainerIDs"][service], dynamic[service], members[service]
                        retired[service] = cid
                    assert retired[service] == cid
                added.write_text(json.dumps(dynamic))
                removed.write_text(json.dumps(retired))
                plan.write_text(json.dumps(definition))
                states.write_text(json.dumps(members))
                with (root / "actions").open("a") as log:
                    log.write(action + "\\n")
                lost = root / ("lose-" + action)
                if lost.exists():
                    lost.unlink()
                    sys.exit(1)
                print(json.dumps(view(definition, members)))
                sys.exit(0)
            if action in ("replace-follower", "replace-owner"):
                parser = argparse.ArgumentParser()
                for flag in ("service", "engine-id", "previous-engine-id"):
                    parser.add_argument("--" + flag, required=True)
                if action == "replace-owner":
                    parser.add_argument("--generation", required=True)
                options = parser.parse_args(args)
                service = options.service
                dynamic = json.loads(added.read_text()) if added.exists() else {}
                if action == "replace-owner":
                    current = view(definition, members)
                    rows = json.loads((root / "state.json").read_text())["EnginePodContainers"]
                    cohort = rows[options.engine_id].get("ownerFollowers", {})
                    assert options.generation == current["generation"]
                    if cohort:
                        assert sorted(cohort) == current["replaceableOwnerGroups"][service]
                        assert all(members[k] in ("created", "exited") and current["engineContainerIDs"][k] == v for k,v in cohort.items())
                    else:
                        assert service in current["replaceableOwners"]
                    assert rows[options.engine_id]["enrollment"] == {"generation": options.generation, "kind": "owner"}
                    assert rows[options.engine_id]["replaces"] == options.previous_engine_id
                    assert rows[options.previous_engine_id]["removed"]
                else:
                    assert (service == "side" or service in dynamic) and members["db"] == "running"
                assert members[service] in ("exited", "created")
                assert definition["engineContainerIDs"][service]["id"] == options.previous_engine_id
                replacement = json.load(sys.stdin)
                assert {k:v for k,v in replacement["engineContainerIDs"].items() if k != service} == {
                    k:v for k,v in definition["engineContainerIDs"].items() if k != service}
                assert replacement["engineNetworkIDs"] == definition["engineNetworkIDs"]
                assert replacement["projectNetworkKeys"] == definition["projectNetworkKeys"]
                assert replacement["engineContainerIDs"][service]["id"] == options.engine_id
                assert (root / ("pin-" + options.engine_id)).is_file()
                members[service] = "created"
                states.write_text(json.dumps(members))
                plan.write_text(json.dumps(replacement))
                rows = json.loads((root / "state.json").read_text())["EnginePodContainers"]
                if action == "replace-owner" or service in dynamic or (rows[options.engine_id].get("enrollment") or {}).get("ownerID"):
                    dynamic[service] = options.engine_id
                    added.write_text(json.dumps(dynamic))
                with (root / "actions").open("a") as log:
                    log.write(action + "\\n")
                if (root / "lose-reply").exists():
                    (root / "unreachable").touch()
                    sys.exit(1)
                print(json.dumps(view(replacement, members)))
                sys.exit(0)
            assert args[0] == "--service" and args[2] == "--engine-id"
            service = args[1]
            assert args[3] == definition["engineContainerIDs"][service]["id"]
            if action == "start-member":
                members[service] = "running"
            elif action == "stop-member":
                assert args[4:5] == ["--timeout"]
                members[service] = "exited"
            elif action == "down":
                assert all(v != "running" for v in members.values())
                plan.unlink()
                receipt.unlink()
            else:
                raise AssertionError(action)
            states.write_text(json.dumps(members))
        with (root / "actions").open("a") as log:
            log.write(action + "\\n")
        print("{}")
        """
}

@Test func enginePodLifecycleGuardsExternalVolumeAndKeepsItsDataAfterTeardown() async throws {
    let fixture = try await EnginePodLifecycleFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let volume = try await fixture.request("POST", "/volumes/create", ["Name": "tool-cache"], status: 201)
    let directory = try #require(volume["Mountpoint"].optionalString)
    let network = try await fixture.request("POST", "/networks/create", fixture.network, status: 201)["Id"].string
    let owner = try await fixture.create("db", networkID: network, mounts: [])
    let destination = "/tools"
    let mounts: [JSON] = [
        [
            "Type": "volume", "Source": "tool-cache", "Target": .string(destination),
            "ReadOnly": true, "VolumeOptions": ["NoCopy": true],
        ]
    ]
    let side = try await fixture.create("side", networkID: network, owner: owner, mounts: mounts)
    let inspect = try await fixture.request("GET", "/containers/" + side + "/json")
    let mount = try #require(inspect["Mounts"].array.first)
    #expect(mount["Type"] == "volume" && mount["Name"] == "tool-cache")
    #expect(
        mount["Source"] == .string(directory) && mount["Destination"] == .string(destination) && mount["RW"] == false)
    let prune = "/volumes/prune?filters=%7B%22all%22%3A%5B%22true%22%5D%7D"
    #expect(try await fixture.request("POST", prune)["VolumesDeleted"].array.isEmpty)
    _ = try await fixture.request("DELETE", "/volumes/tool-cache", status: 409)
    _ = try await fixture.request("POST", "/containers/" + owner + "/start", status: 204)
    let plan = try JSON.decode(Data(contentsOf: fixture.directory.appendingPathComponent("plan.json")))
    let guestMount = try #require(plan["members"].array.last?["mounts"].array.first)
    #expect(guestMount["source"] == "tool-cache" && guestMount["externalDirectory"].array.count == 2)
    _ = try await fixture.request("DELETE", "/containers/" + side + "?v=1", status: 204)
    _ = try await fixture.request("DELETE", "/volumes/tool-cache", status: 409)
    #expect(try await fixture.request("POST", prune)["VolumesDeleted"].array.isEmpty)
    let file = directory + "/user-data"
    try "retained".write(toFile: file, atomically: true, encoding: .utf8)
    _ = try await fixture.request("DELETE", "/containers/" + owner + "?force=1&v=1", status: 204)
    _ = try await fixture.request("DELETE", "/networks/" + network, status: 204)
    #expect(try await fixture.request("GET", "/volumes/tool-cache") == volume)
    #expect(try String(contentsOfFile: file, encoding: .utf8) == "retained")
    _ = try await fixture.request("DELETE", "/volumes/tool-cache", status: 204)
}

@Test func enginePodHealthRejectsImageDefaultOnAnOlderLiveSupervisor() async throws {
    let fixture = try await EnginePodLifecycleFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let ids = try await fixture.runningGroup()
    var image = fixtureImage
    var variant = try #require(image["variants"].array.first)
    variant["config"]["config"]["Healthcheck"] = ["Test": ["CMD", "probe"]]
    image["variants"] = .array([variant])
    image["configuration"]["descriptor"]["digest"] = .string(EnginePodLifecycleFixture.imageID)
    await fixture.runtime.setImageLookupOverrides(["alpine:3.22": image])
    _ = try await fixture.create("client", networkID: ids.network, owner: ids.owner, status: 409)
    _ = try await fixture.request("GET", "/containers/cold-client-1/json", status: 404)
}

@Test func enginePodLifecycleCancellingAStagedComposeReplacementKeepsTheOldFollowerRunning() async throws {
    let fixture = try await EnginePodLifecycleFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let ids = try await fixture.runningGroup()
    let candidate = try await fixture.composeReplacement(ids)
    let temporary = String(ids.follower.prefix(12)) + "_cold-side-1"
    let staged = try await fixture.request("GET", "/containers/" + temporary + "/json")
    #expect(staged["Id"] == .string(candidate) && staged["State"]["Status"] == "created")
    #expect(staged["Config"]["Labels"]["com.docker.compose.replace"] == "side-1")
    _ = try await fixture.request("POST", "/containers/" + candidate + "/start", status: 409)
    _ = try await fixture.request("POST", "/containers/" + candidate + "/rename?name=cold-side-1", status: 409)
    _ = try await fixture.request("DELETE", "/containers/" + candidate + "?force=1", status: 204)
    _ = try await fixture.request("GET", "/containers/" + candidate + "/json", status: 404)
    #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("pin-" + candidate).path))
    for (service, id) in [("side", ids.follower), ("db", ids.owner)] {
        let inspect = try await fixture.request("GET", "/containers/cold-" + service + "-1/json")
        #expect(inspect["Id"] == .string(id))
        _ = try await fixture.request("POST", "/containers/" + id + "/start", status: 304)
    }
    let actions = try String(contentsOf: fixture.directory.appendingPathComponent("actions"), encoding: .utf8)
    #expect(actions.split(separator: "\n") == ["up", "start-member", "start-member"])
}

@Test(arguments: [false, true])
func enginePodLifecycleReplacesAComposeFollowerAfterRenameAndRecoversALostReply(loseReply: Bool) async throws {
    let directory = URL(fileURLWithPath: try temporaryDirectory())
    defer { try? FileManager.default.removeItem(at: directory) }
    let ids: (network: String, owner: String, follower: String)
    let candidate: String
    do {
        let fixture = try await EnginePodLifecycleFixture(directory: directory)
        ids = try await fixture.runningGroup()
        candidate = try await fixture.composeReplacement(ids)
        _ = try await fixture.request("POST", "/containers/" + ids.follower + "/stop?t=0", status: 204)
        _ = try await fixture.request("DELETE", "/containers/" + ids.follower, status: 204)
        _ = try await fixture.request("GET", "/containers/" + ids.follower + "/json", status: 404)
        _ = try await fixture.request("POST", "/containers/" + candidate + "/rename?name=cold-side-1", status: 204)
        let canonical = try await fixture.request("GET", "/containers/cold-side-1/json")
        #expect(canonical["Id"] == .string(candidate) && canonical["Name"] == "/cold-side-1")
        #expect(canonical["HostConfig"]["NetworkMode"] == .string("container:" + ids.owner))
        if loseReply {
            try Data().write(to: fixture.directory.appendingPathComponent("lose-reply"))
            _ = try await fixture.request("POST", "/containers/" + candidate + "/start", status: 409)
            try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("unreachable"))
        }
    }
    let resumed = try await EnginePodLifecycleFixture(directory: directory)
    _ = try await resumed.request("POST", "/containers/" + candidate + "/start", status: 204)
    _ = try await resumed.request("POST", "/containers/" + candidate + "/start", status: 304)
    _ = try await resumed.request("POST", "/containers/" + ids.owner + "/start", status: 304)
    let plan = try JSON.decode(Data(contentsOf: directory.appendingPathComponent("plan.json")))
    #expect(plan["engineContainerIDs"]["db"]["id"] == .string(ids.owner))
    #expect(plan["engineContainerIDs"]["side"]["id"] == .string(candidate))
    let actions = try String(contentsOf: directory.appendingPathComponent("actions"), encoding: .utf8)
    #expect(
        actions.split(separator: "\n") == [
            "up", "start-member", "start-member", "stop-member", "replace-follower", "start-member",
        ])
}

@Test func enginePodLifecycleCanRecreateARemovedFollowerUnderItsCanonicalName() async throws {
    let fixture = try await EnginePodLifecycleFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let ids = try await fixture.runningGroup()
    _ = try await fixture.request("DELETE", "/containers/" + ids.follower + "?force=1", status: 204)
    let candidate = try await fixture.create("side", networkID: ids.network, owner: ids.owner)
    #expect(candidate.count == 64 && candidate != ids.follower)
    _ = try await fixture.request("GET", "/containers/" + ids.follower + "/json", status: 404)
    _ = try await fixture.request("POST", "/containers/cold-side-1/start", status: 204)
    _ = try await fixture.request("POST", "/containers/" + candidate + "/start", status: 304)
    _ = try await fixture.request("POST", "/containers/" + ids.owner + "/start", status: 304)
    let plan = try JSON.decode(Data(contentsOf: fixture.directory.appendingPathComponent("plan.json")))
    #expect(plan["engineContainerIDs"]["db"]["id"] == .string(ids.owner))
    #expect(plan["engineContainerIDs"]["side"]["id"] == .string(candidate))
}

@Test func enginePodLiveEnrollmentPinsAndRecoversAcrossLostAddAndRemoveReplies() async throws {
    let directory = URL(fileURLWithPath: try temporaryDirectory())
    defer { try? FileManager.default.removeItem(at: directory) }
    let ids: (network: String, owner: String, follower: String)
    let target: String
    let pending: String
    let plan = directory.appendingPathComponent("plan.json")
    func installedIDs() throws -> [String: JSON] {
        try JSON.decode(Data(contentsOf: plan))["engineContainerIDs"].object
    }
    do {
        let fixture = try await EnginePodLifecycleFixture(directory: directory)
        ids = try await fixture.runningGroup()
        target = try await fixture.create("extra", networkID: ids.network, owner: ids.owner)
        pending = try await fixture.create("later", networkID: ids.network, owner: ids.owner)
        #expect(try Set(installedIDs().keys) == ["db", "side"])
        #expect(try await fixture.request("GET", "/containers/" + target + "/json")["State"]["Status"] == "created")
        _ = try await fixture.request("POST", "/containers/" + target + "/stop", status: 304)
        try Data().write(to: directory.appendingPathComponent("lose-add-follower"))
        _ = try await fixture.request("POST", "/containers/" + target + "/start", status: 409)
    }
    #expect(try Set(installedIDs().keys) == ["db", "side", "extra"])
    do {
        let resumed = try await EnginePodLifecycleFixture(directory: directory)
        _ = try await resumed.request("POST", "/containers/" + target + "/start", status: 204)
        _ = try await resumed.request("POST", "/containers/" + target + "/start", status: 304)
        _ = try await resumed.request("DELETE", "/containers/" + target, status: 409)
        _ = try await resumed.request("DELETE", "/containers/" + pending, status: 204)
        try Data().write(to: directory.appendingPathComponent("lose-remove-follower"))
        _ = try await resumed.request("DELETE", "/containers/" + target + "?force=1", status: 409)
    }
    #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("pin-" + target).path))
    let final = try await EnginePodLifecycleFixture(directory: directory)
    _ = try await final.request("POST", "/containers/" + target + "/start", status: 409)
    _ = try await final.request("DELETE", "/containers/" + target + "?force=1", status: 204)
    _ = try await final.request("GET", "/containers/" + target + "/json", status: 404)
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("pin-" + target).path))
    let next = try await final.create("extra", networkID: ids.network, owner: ids.owner)
    #expect(next != target)
    _ = try await final.request("POST", "/containers/" + next + "/start", status: 204)
    #expect(try installedIDs()["db"]?["id"] == .string(ids.owner))
    #expect(try installedIDs()["side"]?["id"] == .string(ids.follower))
    #expect(try installedIDs()["extra"]?["id"] == .string(next))
    let actions = try String(contentsOf: directory.appendingPathComponent("actions"), encoding: .utf8)
    #expect(actions.split(separator: "\n").filter { $0 == "add-follower" }.count == 2)
    #expect(try await final.runtime.containers().isEmpty)
}

@Test func enginePodLiveEnrollmentRequiresAnEligibleOwnerAndExistingDirectoryAccess() async throws {
    let fixture = try await EnginePodLifecycleFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let network = try await fixture.request("POST", "/networks/create", fixture.network, status: 201)["Id"].string
    let owner = try await fixture.create("db", networkID: network, mounts: [])
    let shared = fixture.directory.appendingPathComponent("shared")
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: false)
    let binder: JSON = ["Type": "bind", "Source": .string(shared.path), "Target": "/original", "ReadOnly": true]
    let side = try await fixture.create("side", networkID: network, owner: owner, mounts: [binder])
    _ = try await fixture.request("POST", "/containers/" + owner + "/start", status: 204)
    _ = try await fixture.request("POST", "/containers/" + side + "/start", status: 204)
    var mount = binder
    mount["Target"] = "/alternate"
    _ = try await fixture.create("extra", networkID: network, owner: owner, mounts: [mount])
    mount["ReadOnly"] = false
    _ = try await fixture.create("writer", networkID: network, owner: owner, mounts: [mount], status: 409)
    mount["Source"] = .string(fixture.directory.path)
    _ = try await fixture.create("foreign", networkID: network, owner: owner, mounts: [mount], status: 409)
    try Data().write(to: fixture.directory.appendingPathComponent("no-owner-support"))
    _ = try await fixture.create("other", networkID: network, mounts: [], status: 409)
    _ = try await fixture.create("nested", networkID: network, owner: side, status: 409)
}

@Test func enginePodIndependentOwnerCanBeAddedAndRemovedAcrossLostHostReplies() async throws {
    let directory = URL(fileURLWithPath: try temporaryDirectory())
    defer { try? FileManager.default.removeItem(at: directory) }
    let ids: (network: String, owner: String, follower: String)
    let worker: String
    do {
        let fixture = try await EnginePodLifecycleFixture(directory: directory)
        ids = try await fixture.runningGroup()
        worker = try await fixture.create("worker", networkID: ids.network, mounts: [])
        #expect(try await fixture.request("GET", "/containers/" + worker + "/json")["State"]["Status"] == "created")
        try Data().write(to: directory.appendingPathComponent("lose-add-owner"))
        _ = try await fixture.request("POST", "/containers/" + worker + "/start", status: 409)
    }
    let resumed = try await EnginePodLifecycleFixture(directory: directory)
    _ = try await resumed.request("POST", "/containers/" + worker + "/start", status: 204)
    _ = try await resumed.request("POST", "/containers/" + ids.owner + "/start", status: 304)
    try Data().write(to: directory.appendingPathComponent("lose-remove-owner"))
    _ = try await resumed.request("DELETE", "/containers/" + worker + "?force=1", status: 409)
    _ = try await resumed.request("DELETE", "/containers/" + worker, status: 204)
    _ = try await resumed.request("GET", "/containers/" + worker + "/json", status: 404)
    _ = try await resumed.request("POST", "/containers/" + ids.follower + "/start", status: 304)
    let next = try await resumed.create("worker", networkID: ids.network, mounts: [])
    #expect(next != worker)
}

@Test func enginePodOwnerReplacementFencesTheStoppedFollowerUntilComposeRecreatesIt() async throws {
    let fixture = try await EnginePodLifecycleFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let ids = try await fixture.runningGroup()
    let stagedName = String(ids.owner.prefix(12)) + "_cold-db-1"
    func stage(_ status: Int) async throws -> String {
        try await fixture.create(
            "db", networkID: ids.network, name: stagedName, replacementLabel: "db-1", status: status)
    }
    _ = try await stage(409)
    _ = try await fixture.request("POST", "/containers/" + ids.follower + "/stop", status: 204)
    let owner = try await stage(201)
    _ = try await fixture.request("POST", "/containers/" + ids.follower + "/start", status: 409)
    _ = try await fixture.request("POST", "/containers/" + ids.owner + "/stop", status: 204)
    _ = try await fixture.request("DELETE", "/containers/" + ids.owner, status: 204)
    _ = try await fixture.request("POST", "/containers/" + owner + "/rename?name=cold-db-1", status: 204)
    let follower = try await fixture.create(
        "side", networkID: ids.network, owner: owner, name: String(ids.follower.prefix(12)) + "_cold-side-1",
        replacementLabel: "side-1")
    let inspected = try await fixture.request("GET", "/containers/" + ids.follower + "/json")
    #expect(inspected["HostConfig"]["NetworkMode"] == .string("container:" + ids.owner))
    _ = try await fixture.request("DELETE", "/containers/" + ids.follower, status: 204)
    #expect(
        FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("pin-" + ids.follower).path))
    _ = try await fixture.request("POST", "/containers/" + follower + "/rename?name=cold-side-1", status: 204)
    _ = try await fixture.request("POST", "/containers/" + follower + "/start", status: 409)
    _ = try await fixture.request("POST", "/containers/" + owner + "/start", status: 204)
    _ = try await fixture.request("POST", "/containers/" + follower + "/start", status: 204)
    let updated = try await fixture.request("GET", "/containers/" + follower + "/json")
    #expect(updated["HostConfig"]["NetworkMode"] == .string("container:" + owner))
    #expect(
        !FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("pin-" + ids.follower).path))
    _ = try await fixture.request("DELETE", "/containers/" + follower + "?force=1", status: 204)
    let plan = try JSON.decode(Data(contentsOf: fixture.directory.appendingPathComponent("plan.json")))
    #expect(plan["engineContainerIDs"]["side"] == .null)
    _ = try await fixture.request("DELETE", "/containers/" + owner + "?force=1", status: 204)
}

@Test func enginePodOwnerStagingRequiresTheWholeSelectedNamespaceGroup() throws {
    let owner = String(repeating: "1", count: 64)
    let app = String(repeating: "2", count: 64)
    let jobs = String(repeating: "3", count: 64)
    let ids = ["db": owner, "app": app, "jobs": jobs]
    let receipts: [String: JSON] = Dictionary(
        uniqueKeysWithValues: ids.map { name, id in
            (id, ["project": "workspace", "service": .string(name), "member": ["namespaceOwner": "db"]])
        })
    let view: JSON = [
        "engineContainerIDs": .strings(ids),
        "replaceableOwnerGroups": ["db": ["app", "jobs"]],
        "members": ["app": ["state": "running"], "jobs": ["state": "running"]],
    ]
    #expect(throws: APIError.self) {
        try replacementFollowers(owner: "db", view: view, receipts: receipts, selectedToStop: [app])
    }
    #expect(
        try replacementFollowers(owner: "db", view: view, receipts: receipts, selectedToStop: [app, jobs]) == [
            "app": app, "jobs": jobs,
        ])
    let candidate: JSON = ["ownerFollowers": ["app": .string(app), "jobs": .string(jobs)]]
    #expect(throws: APIError.self) {
        try replacementFollowers(owner: "db", view: view, receipts: receipts, candidate: candidate)
    }
}

@Test(arguments: [false, true])
func enginePodReconfiguresAnIndependentOwnerOnBootNetworks(dynamic: Bool) async throws {
    let directory = URL(fileURLWithPath: try temporaryDirectory())
    defer { try? FileManager.default.removeItem(at: directory) }
    let old: String
    let db: String
    let worker: String
    let back: String
    let front: String
    do {
        let fixture = try await EnginePodLifecycleFixture(directory: directory)
        back = try await fixture.request("POST", "/networks/create", fixture.network, status: 201)["Id"].string
        var second = fixture.network
        second["Name"] = "cold_front"
        second["Labels"]["com.docker.compose.network"] = "front"
        front = try await fixture.request("POST", "/networks/create", second, status: 201)["Id"].string
        db = try await fixture.create("db", networkID: back, mounts: [])
        if dynamic {
            _ = try await fixture.create("peer", networkID: front, mounts: [], networkName: "cold_front")
            _ = try await fixture.request("POST", "/containers/" + db + "/start", status: 204)
        }
        old = try await fixture.create("worker", networkID: front, mounts: [], networkName: "cold_front")
        if !dynamic { _ = try await fixture.request("POST", "/containers/" + db + "/start", status: 204) }
        _ = try await fixture.request("POST", "/containers/" + old + "/start", status: 204)
        let temporary = String(old.prefix(12)) + "_cold-worker-1"
        worker = try await fixture.create(
            "worker", networkID: back, mounts: [], name: temporary, replacementLabel: "worker-1")
        _ = try await fixture.request("POST", "/containers/" + worker + "/start", status: 409)
        _ = try await fixture.request("POST", "/containers/" + old + "/stop?t=0", status: 204)
        _ = try await fixture.request("DELETE", "/containers/" + old, status: 204)
        _ = try await fixture.request("POST", "/containers/" + worker + "/rename?name=cold-worker-1", status: 204)
        let stateFile = directory.appendingPathComponent("pods/cold/state.json")
        let generation = try Data(contentsOf: stateFile)
        try (["generation": .string(String(repeating: "b", count: 24))] as JSON).data().write(to: stateFile)
        _ = try await fixture.request("POST", "/containers/" + worker + "/start", status: 409)
        try generation.write(to: stateFile)
        try Data().write(to: directory.appendingPathComponent("lose-reply"))
        _ = try await fixture.request("POST", "/containers/" + worker + "/start", status: 409)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("unreachable"))
    }
    let resumed = try await EnginePodLifecycleFixture(directory: directory)
    _ = try await resumed.request("POST", "/containers/" + worker + "/start", status: 204)
    _ = try await resumed.request("POST", "/containers/" + db + "/start", status: 304)
    let inspect = try await resumed.request("GET", "/containers/cold-worker-1/json")
    #expect(
        inspect["Id"] == .string(worker)
            && inspect["NetworkSettings"]["Networks"]["cold_back"]["NetworkID"] == .string(back))
    _ = try await resumed.request("GET", "/containers/" + old + "/json", status: 404)
    let plan = try JSON.decode(Data(contentsOf: directory.appendingPathComponent("plan.json")))
    #expect(plan["engineNetworkIDs"] == ["cold_back": .string(back), "cold_front": .string(front)])
    let actions = try String(contentsOf: directory.appendingPathComponent("actions"), encoding: .utf8)
    #expect(actions.split(separator: "\n").filter { $0 == "replace-owner" }.count == 1)
    _ = try await resumed.request("DELETE", "/containers/" + worker + "?force=1", status: 204)
    _ = try await resumed.request("POST", "/containers/" + db + "/start", status: 304)
    let next = try await resumed.create("worker", networkID: front, mounts: [], networkName: "cold_front")
    _ = try await resumed.request("POST", "/containers/" + next + "/start", status: 204)
}

@Test func enginePodOwnerReplacementRejectsFollowersAndForeignDisksBeforeStopping() async throws {
    let fixture = try await EnginePodLifecycleFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let ids = try await fixture.runningGroup()
    let worker = try await fixture.create("worker", networkID: ids.network, mounts: [])
    _ = try await fixture.request("POST", "/containers/" + worker + "/start", status: 204)
    let temporary = String(worker.prefix(12)) + "_cold-worker-1"
    func stage(_ status: Int, mounts: [JSON]? = []) async throws -> String {
        try await fixture.create(
            "worker", networkID: ids.network, mounts: mounts, name: temporary, replacementLabel: "worker-1",
            status: status)
    }
    _ = try await stage(409, mounts: nil)  // cold_data is attached to db.
    let flag = fixture.directory.appendingPathComponent("no-owner-replacement")
    try Data().write(to: flag)
    _ = try await stage(409)
    try FileManager.default.removeItem(at: flag)
    let follower = try await fixture.create("queued", networkID: ids.network, owner: worker)
    _ = try await stage(409)
    _ = try await fixture.request("DELETE", "/containers/" + follower, status: 204)
    let staged = try await stage(201)
    _ = try await fixture.create("queued", networkID: ids.network, owner: worker, status: 409)
    _ = try await fixture.request("DELETE", "/containers/" + staged, status: 204)
    _ = try await fixture.request("POST", "/containers/" + worker + "/start", status: 304)
}

@Test(arguments: [false, true])
func enginePodOwnerRecreationSupportsRemovedPredecessorAndLastCandidate(cancel: Bool) async throws {
    let fixture = try await EnginePodLifecycleFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let network = try await fixture.request("POST", "/networks/create", fixture.network, status: 201)["Id"].string
    let old = try await fixture.create("worker", networkID: network, mounts: [])
    var peer: String?
    if !cancel { peer = try await fixture.create("db", networkID: network, mounts: []) }
    _ = try await fixture.request("POST", "/containers/" + old + "/start", status: 204)
    if let peer { _ = try await fixture.request("POST", "/containers/" + peer + "/start", status: 204) }
    if cancel {
        let staged = try await fixture.create(
            "worker", networkID: network, mounts: [], name: String(old.prefix(12)) + "_cold-worker-1",
            replacementLabel: "worker-1")
        _ = try await fixture.request("DELETE", "/containers/" + old + "?force=1", status: 204)
        _ = try await fixture.request("DELETE", "/containers/" + staged, status: 204)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("plan.json").path))
    } else {
        _ = try await fixture.request("DELETE", "/containers/" + old + "?force=1", status: 204)
        let worker = try await fixture.create("worker", networkID: network, mounts: [])
        _ = try await fixture.request("POST", "/containers/" + worker + "/start", status: 204)
        if let peer { _ = try await fixture.request("POST", "/containers/" + peer + "/start", status: 304) }
    }
}

@Test func enginePodReplacementPinsNewBindAndPreservesExistingPermissions() async throws {
    let fixture = try await EnginePodLifecycleFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let network = try await fixture.request("POST", "/networks/create", fixture.network, status: 201)["Id"].string
    let owner = try await fixture.create("db", networkID: network, mounts: [])
    let old = fixture.directory.appendingPathComponent("shared")
    let new = fixture.directory.appendingPathComponent("fresh")
    for path in [old, new] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false) }
    let readOnly: JSON = ["Type": "bind", "Source": .string(old.path), "Target": "/docs", "ReadOnly": true]
    let added: JSON = ["Type": "bind", "Source": .string(new.path), "Target": "/fresh", "ReadOnly": true]
    let app = try await fixture.create("side", networkID: network, owner: owner, mounts: [readOnly])
    for id in [owner, app] { _ = try await fixture.request("POST", "/containers/" + id + "/start", status: 204) }
    func candidate(_ mounts: [JSON], status: Int) async throws -> String {
        try await fixture.create(
            "side", networkID: network, owner: owner, mounts: mounts,
            name: String(app.prefix(12)) + "_cold-side-1", replacementLabel: "side-1", status: status)
    }
    _ = try await candidate([readOnly, added], status: 409)
    try Data().write(to: fixture.directory.appendingPathComponent("live-binds"))
    var broad = added
    broad["Source"] = .string(fixture.directory.path)
    broad["ReadOnly"] = false
    _ = try await candidate([readOnly, broad], status: 409)
    _ = try await candidate([added], status: 409)
    let target = try await candidate([readOnly, added], status: 201)
    let receipt = try JSON.decode(Data(contentsOf: fixture.directory.appendingPathComponent("state.json")))[
        "EnginePodContainers"][target]
    let attributes = try FileManager.default.attributesOfItem(atPath: new.path)
    let device = try #require(attributes[.systemNumber] as? NSNumber)
    let inode = try #require(attributes[.systemFileNumber] as? NSNumber)
    #expect(receipt["liveBindIdentities"] == ["/fresh": [.integer(device.int64Value), .integer(inode.int64Value)]])
    #expect(receipt["liveBindGeneration"] == .string(String(repeating: "a", count: 24)))
    _ = try await fixture.request("DELETE", "/containers/" + target, status: 204)
    for id in [owner, app] { _ = try await fixture.request("POST", "/containers/" + id + "/start", status: 304) }
}

@Test(arguments: [false, true])
func enginePodLastIndependentOwnerReleasesProjectWhetherStartedOrCreated(start: Bool) async throws {
    let fixture = try await EnginePodLifecycleFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let ids = try await fixture.runningGroup()
    let worker = try await fixture.create("worker", networkID: ids.network, mounts: [])
    if start { _ = try await fixture.request("POST", "/containers/" + worker + "/start", status: 204) }
    for id in [ids.follower, ids.owner, worker] {
        _ = try await fixture.request("DELETE", "/containers/" + id + "?force=1", status: 204)
    }
    #expect(try await fixture.request("GET", "/containers/json?all=1") == [])
    #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("plan.json").path))
    _ = try await fixture.request("DELETE", "/networks/" + ids.network, status: 204)
}

@Test func enginePodLiveEnrollmentStagedReplacementRemainsIndependentlyRemovable() async throws {
    let fixture = try await EnginePodLifecycleFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let ids = try await fixture.runningGroup()
    let first = try await fixture.create("extra", networkID: ids.network, owner: ids.owner)
    _ = try await fixture.request("POST", "/containers/" + first + "/start", status: 204)
    let staged = try await fixture.create(
        "extra", networkID: ids.network, owner: ids.owner,
        name: String(first.prefix(12)) + "_cold-extra-1", replacementLabel: "extra-1")
    _ = try await fixture.request("POST", "/containers/" + first + "/stop", status: 204)
    _ = try await fixture.request("DELETE", "/containers/" + first, status: 204)
    _ = try await fixture.request("POST", "/containers/" + staged + "/rename?name=cold-extra-1", status: 204)
    _ = try await fixture.request("POST", "/containers/" + staged + "/start", status: 204)
    _ = try await fixture.request("DELETE", "/containers/" + staged + "?force=1", status: 204)
    let plan = try JSON.decode(Data(contentsOf: fixture.directory.appendingPathComponent("plan.json")))
    #expect(plan["engineContainerIDs"]["extra"] == .null)
    #expect(plan["engineContainerIDs"]["db"]["id"] == .string(ids.owner))
    #expect(plan["engineContainerIDs"]["side"]["id"] == .string(ids.follower))
    let actions = try String(contentsOf: fixture.directory.appendingPathComponent("actions"), encoding: .utf8)
    #expect(actions.contains("replace-follower") && actions.contains("remove-follower"))
}

@Test func enginePodLifecycleCreatedContainersCanBeDiscoveredAndRemovedBeforeTheFirstStart() async throws {
    let fixture = try await EnginePodLifecycleFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let ids = try await fixture.createGroup()
    let owner = try await fixture.request("GET", "/containers/cold-db-1/json")
    let follower = try await fixture.request("GET", "/containers/" + ids.follower.prefix(12) + "/json")
    #expect(owner["Id"] == .string(ids.owner) && follower["Id"] == .string(ids.follower))
    #expect(owner["Image"] == .string(EnginePodLifecycleFixture.imageID))
    #expect(owner["State"]["Status"] == "created" && follower["State"]["Running"] == false)
    #expect(owner["Config"]["Labels"]["com.docker.compose.project"] == "cold")
    #expect(follower["Config"]["Labels"]["com.docker.compose.service"] == "side")
    #expect(owner["HostConfig"]["NetworkMode"] == "cold_back")
    #expect(follower["HostConfig"]["NetworkMode"] == .string("container:" + ids.owner))
    let endpoint = owner["NetworkSettings"]["Networks"]["cold_back"]
    #expect(endpoint["NetworkID"] == .string(ids.network) && endpoint["IPAddress"] == "")
    #expect(endpoint["Aliases"].strings.sorted() == ["cold-db-1", "db"])
    #expect(follower["NetworkSettings"]["Networks"] == [:])
    #expect(owner["Mounts"].array.first?["Name"] == "cold_data")
    #expect(owner["Mounts"].array.first?["Destination"] == "/data")
    let listed = try await fixture.request(
        "GET", #"/containers/json?all=1&filters={"label":["com.docker.compose.project=cold"],"status":["created"]}"#)
    #expect(Set(listed.array.map { $0["Id"].string }) == [ids.owner, ids.follower])
    #expect(listed.array.allSatisfy { $0["State"] == "created" })
    #expect(try await fixture.request("GET", "/containers/json") == [])
    _ = try await fixture.create("db", networkID: ids.network, status: 409)
    _ = try await fixture.request("DELETE", "/containers/" + ids.owner + "?force=1", status: 409)
    _ = try await fixture.request("DELETE", "/networks/" + ids.network, status: 409)
    _ = try await fixture.request("DELETE", "/volumes/cold_data", status: 409)
    _ = try await fixture.request("DELETE", "/containers/" + ids.follower + "?v=1", status: 204)
    _ = try await fixture.request("DELETE", "/containers/" + ids.owner + "?v=1", status: 204)
    #expect(try await fixture.request("GET", "/containers/json?all=1") == [])
    _ = try await fixture.request("GET", "/containers/" + ids.owner + "/json", status: 404)
    let retained = try await fixture.request("GET", "/volumes/cold_data")
    #expect(try await fixture.request("POST", "/volumes/create", fixture.volume, status: 201) == retained)
    _ = try await fixture.request("DELETE", "/networks/" + ids.network, status: 204)
    let next = try await fixture.createGroup()
    #expect(next.network != ids.network && next.owner != ids.owner && next.follower != ids.follower)
    _ = try await fixture.request("GET", "/networks/" + ids.network, status: 404)
    _ = try await fixture.request("DELETE", "/containers/" + next.follower, status: 204)
    _ = try await fixture.request("DELETE", "/containers/" + next.owner, status: 204)
    _ = try await fixture.request("DELETE", "/networks/" + next.network, status: 204)
    _ = try await fixture.request("DELETE", "/volumes/cold_data", status: 204)
    _ = try await fixture.request("GET", "/volumes/cold_data", status: 404)
    #expect(try await fixture.runtime.containers().isEmpty)
    let files = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
    #expect(!files.contains { $0.hasPrefix("pin-") })
    #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("actions").path))
}

@Test func enginePodLifecycleFirstStartSubmitsTheGroupAndRemovalUsesAuthoritativeStatus() async throws {
    let fixture = try await EnginePodLifecycleFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let ids = try await fixture.createGroup()
    let owner = "/containers/" + ids.owner
    let follower = "/containers/" + ids.follower
    var retagged = fixtureImage
    retagged["configuration"]["descriptor"]["digest"] = .string("sha256:" + String(repeating: "d", count: 64))
    await fixture.runtime.setImageLookupOverrides(["alpine:3.22": retagged])
    for id in [ids.owner, ids.follower] {
        let pin = fixture.directory.appendingPathComponent("pin-" + id)
        #expect(try String(contentsOf: pin, encoding: .utf8) == EnginePodLifecycleFixture.imageID)
    }
    _ = try await fixture.request("POST", owner + "/start", status: 204)
    let plan = try JSON.decode(Data(contentsOf: fixture.directory.appendingPathComponent("plan.json")))
    #expect(plan["id"] == "cold" && plan["projectNetworks"] == ["cold_back"])
    #expect(plan["engineContainerIDs"]["db"]["id"] == .string(ids.owner))
    #expect(plan["engineContainerIDs"]["side"]["id"] == .string(ids.follower))
    for service in ["db", "side"] {
        #expect(plan["engineContainerIDs"][service]["imageID"] == .string(EnginePodLifecycleFixture.imageID))
        #expect(plan["engineContainerIDs"][service]["pinned"] == true)
    }
    #expect(plan["engineNetworkIDs"]["cold_back"] == .string(ids.network))
    #expect(plan["projectNetworkKeys"]["cold_back"] == "back")
    #expect(plan["members"].array.map { $0["name"] } == ["db", "side"])
    #expect(plan["members"].array.map { $0["namespaceOwner"] } == ["db", "db"])
    _ = try await fixture.request("POST", owner + "/start", status: 304)
    _ = try await fixture.request("POST", follower + "/stop", status: 304)
    _ = try await fixture.request("POST", follower + "/start", status: 204)
    _ = try await fixture.request("DELETE", follower, status: 409)
    let unreachable = fixture.directory.appendingPathComponent("unreachable")
    try Data().write(to: unreachable)
    _ = try await fixture.request("DELETE", follower + "?force=1", status: 409)
    _ = try await fixture.request("GET", follower + "/json")
    try FileManager.default.removeItem(at: unreachable)
    _ = try await fixture.request("DELETE", follower + "?force=1", status: 204)
    _ = try await fixture.request("GET", follower + "/json", status: 404)
    _ = try await fixture.request("POST", owner + "/stop?t=0", status: 204)
    _ = try await fixture.request("DELETE", owner, status: 204)
    #expect(try await fixture.request("GET", "/containers/json?all=1") == [])
    let actions = try String(contentsOf: fixture.directory.appendingPathComponent("actions"), encoding: .utf8)
    #expect(
        actions.split(separator: "\n") == ["up", "start-member", "start-member", "stop-member", "stop-member", "down"])
    #expect(try await fixture.runtime.containers().isEmpty)
    let files = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
    #expect(!files.contains { $0.hasPrefix("pin-") })
}

@Test func enginePodLifecycleFailedImageReleaseIsRetriedBeforeRecreatingTheService() async throws {
    let directory = URL(fileURLWithPath: try temporaryDirectory())
    defer { try? FileManager.default.removeItem(at: directory) }
    let ids: (network: String, owner: String, follower: String)
    let refused = directory.appendingPathComponent("refused-release")
    do {
        let fixture = try await EnginePodLifecycleFixture(directory: directory)
        ids = try await fixture.createGroup()
        try ids.follower.write(to: refused, atomically: true, encoding: .utf8)
        _ = try await fixture.request("DELETE", "/containers/" + ids.follower, status: 409)
        _ = try await fixture.request("GET", "/containers/" + ids.follower + "/json", status: 404)
    }
    let oldPin = directory.appendingPathComponent("pin-" + ids.follower)
    #expect(FileManager.default.fileExists(atPath: oldPin.path))
    try FileManager.default.removeItem(at: refused)
    let fixture = try await EnginePodLifecycleFixture(directory: directory)
    let newID = try await fixture.create("side", networkID: ids.network, owner: ids.owner)
    #expect(newID.count == 64 && newID != ids.follower)
    #expect(!FileManager.default.fileExists(atPath: oldPin.path))
    for id in [ids.owner, newID] {
        let pin = fixture.directory.appendingPathComponent("pin-" + id)
        #expect(try String(contentsOf: pin, encoding: .utf8) == EnginePodLifecycleFixture.imageID)
    }
    _ = try await fixture.request("DELETE", "/containers/" + newID, status: 204)
    _ = try await fixture.request("DELETE", "/containers/" + ids.owner, status: 204)
    let files = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
    #expect(!files.contains { $0.hasPrefix("pin-") })
}

@Test func customComposeSelectedPodCreatesWholeGroupAndReplacesOnlyFollower() async throws {
    let fixture = try await EnginePodLifecycleFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let socket = fixture.directory.appendingPathComponent("api.sock").path
    let server = try await GatewayServer.start(gateway: fixture.gateway, socket: socket)
    do {
        var model: JSON = [
            "name": "cold", "networks": ["back": ["name": "cold_back"]], "volumes": ["data": ["name": "cold_data"]],
            "services": [
                "db": [
                    "image": "alpine:3.22", "pull_policy": "never", "networks": ["back": [:]],
                    "volumes": [["type": "volume", "source": "data", "target": "/data"]],
                ],
                "side": [
                    "image": "alpine:3.22", "pull_policy": "never", "network_mode": "service:db",
                    "command": ["sleep", "300"],
                ],
            ],
        ]
        #expect(throws: APIError.self) { try ComposeProject(config: model.data()) }
        #expect(throws: APIError.self) { try ComposeProject(config: model.data(), enginePodProject: "other") }
        func engine(_ model: JSON) throws -> ComposeOrchestrator {
            ComposeOrchestrator(
                project: try ComposeProject(config: model.data(), enginePodProject: "cold"), socket: socket)
        }
        let first = try engine(model)
        #expect(first.project.services.map(\.name) == ["db", "side"])
        try await first.run(.up(wait: false))
        let initial = try await first.listContainers(all: true)
        let owner = try #require(initial.first { $0.service == "db" }?.id)
        let follower = try #require(initial.first { $0.service == "side" }?.id)
        let plan = try JSON.decode(Data(contentsOf: fixture.directory.appendingPathComponent("plan.json")))
        #expect(plan["members"].array.map { $0["namespaceOwner"].string } == ["db", "db"])
        try await first.run(.up(wait: false))
        #expect(try await first.listContainers(all: true).map(\.id) == initial.map(\.id))
        model["services"]["side"]["command"] = ["sleep", "500"]
        let edited = try engine(model)
        try await edited.run(.up(wait: false))
        let changed = try await edited.listContainers(all: true)
        #expect(changed.first { $0.service == "db" }?.id == owner)
        #expect(changed.first { $0.service == "side" }?.id != follower)
        try await edited.run(.stop(services: []))
        try await edited.run(.start(wait: false))
        try await edited.run(.downWithVolumes)
        #expect(try await edited.listContainers(all: true).isEmpty)
        _ = try await fixture.request("GET", "/volumes/cold_data", status: 404)
        #expect(try await fixture.runtime.containers().isEmpty)
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

@Test func customComposeSelectedPodKeepsExistingStockProjectUntouched() async throws {
    let fixture = try await EnginePodLifecycleFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    _ = try await fixture.request("POST", "/networks/create?dockair-engine-pod=other", fixture.network, status: 409)
    let stock: JSON = [
        "Image": "alpine:3.22", "HostConfig": ["NetworkMode": "none"],
        "Labels": ["com.dockair.compose.project": "cold", "com.dockair.compose.service": "existing"],
    ]
    let original = try await fixture.request("POST", "/containers/create?name=cold-existing-1", stock, status: 201)
    let socket = fixture.directory.appendingPathComponent("api.sock").path
    let server = try await GatewayServer.start(gateway: fixture.gateway, socket: socket)
    do {
        let model: JSON = [
            "name": "cold", "networks": ["back": ["name": "cold_back"]],
            "services": ["db": ["image": "alpine:3.22", "networks": ["back": [:]]]],
        ]
        let project = try ComposeProject(config: model.data(), enginePodProject: "cold")
        let engine = ComposeOrchestrator(project: project, socket: socket)
        await #expect(throws: APIError.self) { try await engine.run(.up(wait: false)) }
        await #expect(throws: APIError.self) { try await engine.run(.downWithVolumes) }
        await #expect(throws: APIError.self) { try await engine.run(.downRemovingOrphans(volumes: true)) }
        #expect(try await fixture.request("GET", "/containers/cold-existing-1/json")["Id"] == original["Id"])
        _ = try await fixture.request("GET", "/networks/cold_back", status: 404)
        _ = try await fixture.request("DELETE", "/containers/" + original["Id"].string, status: 204)
        let upstream = try await fixture.createGroup()
        try await expectComposeFailure(409, containing: "another Compose client") {
            try await engine.run(.downRemovingOrphans(volumes: true))
        }
        for id in [upstream.owner, upstream.follower] {
            #expect(try await fixture.request("GET", "/containers/" + id + "/json")["Id"] == .string(id))
        }
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

@Test(.enabled(if: (try? executablePath("docker")) != nil && (try? executablePath("docker-compose")) != nil))
func customComposeUpNoDepsUpdatesOnlyNamedOwnersAndRequiresExistingNamespaces() async throws {
    let fixture = try await EnginePodLifecycleFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let socket = fixture.directory.appendingPathComponent("api.sock").path
    let server = try await GatewayServer.start(gateway: fixture.gateway, socket: socket)
    do {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let file = fixture.directory.appendingPathComponent("compose.json")
        let cli = ProcessRunner(
            binary: root.appendingPathComponent(".build/debug/dockair").path,
            environment: ProcessInfo.processInfo.environment.filter {
                !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("COMPOSE_")
            })
        let args = ["compose", "--socket", socket, "-p", "cold", "-f", file.path, "up", "-d"]
        let standalone: JSON = ["image": "alpine:3.22", "pull_policy": "never", "networks": ["back": [:]]]
        var model: JSON = ["services": ["db": standalone, "worker": standalone], "networks": ["back": [:]]]
        model["services"]["worker"]["depends_on"] = ["db": ["condition": "service_started", "restart": true]]
        model["services"]["side"] = [
            "image": "alpine:3.22", "pull_policy": "never", "network_mode": "service:db",
        ]
        try model.data().write(to: file)
        let missingOwner = try await cli.run(args + ["--no-deps", "side"])
        #expect(missingOwner.code != 0)
        #expect(try await fixture.request("GET", "/containers/json?all=1") == [])
        _ = try await cli.checked(args + ["--no-deps", "worker"])
        let original = try await fixture.request("GET", "/containers/cold-worker-1/json")["Id"]
        _ = try await fixture.request("GET", "/containers/cold-db-1/json", status: 404)
        _ = try await cli.checked(args)
        let db = try await fixture.request("GET", "/containers/cold-db-1/json")["Id"].string
        let side = try await fixture.request("GET", "/containers/cold-side-1/json")
        #expect(side["HostConfig"]["NetworkMode"] == .string("container:" + db))
        #expect(try await fixture.request("GET", "/containers/cold-worker-1/json")["Id"] == original)
        model["services"]["db"]["command"] = ["sleep", "99"]
        model["services"]["worker"]["command"] = ["sleep", "42"]
        try model.data().write(to: file)
        _ = try await fixture.request("POST", "/containers/" + db + "/stop?t=0", status: 204)
        _ = try await cli.checked(args + ["--no-deps", "worker", "side"])
        let updated = try await fixture.request("GET", "/containers/cold-worker-1/json")
        #expect(updated["Id"] != original && updated["Config"]["Cmd"] == ["sleep", "42"])
        #expect(try await fixture.request("GET", "/containers/cold-side-1/json")["Id"] == side["Id"])
        #expect(try await fixture.request("GET", "/containers/cold-db-1/json")["Id"] == .string(db))
        _ = try await fixture.request("POST", "/containers/" + db + "/stop?t=0", status: 304)
        _ = try await cli.checked(args + ["--no-deps", "worker"])
        #expect(try await fixture.request("GET", "/containers/cold-worker-1/json")["Id"] == updated["Id"])
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

@Test func composeDownRemovingOrphansDetachesLiveFollowerBeforeItsNamespaceOwner() async throws {
    let fixture = try await EnginePodLifecycleFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let socket = fixture.directory.appendingPathComponent("api.sock").path
    let server = try await GatewayServer.start(gateway: fixture.gateway, socket: socket)
    do {
        let follower: JSON = ["image": "alpine:3.22", "pull_policy": "never", "network_mode": "service:db"]
        var model: JSON = [
            "name": "cold", "networks": ["back": ["name": "cold_back"]], "volumes": ["data": ["name": "cold_data"]],
            "services": [
                "db": [
                    "image": "alpine:3.22", "pull_policy": "never", "networks": ["back": [:]],
                    "volumes": [["type": "volume", "source": "data", "target": "/data"]],
                ],
                "side": follower,
            ],
        ]
        func engine(_ model: JSON) throws -> ComposeOrchestrator {
            ComposeOrchestrator(
                project: try ComposeProject(config: model.data(), enginePodProject: "cold"), socket: socket)
        }
        let base = try engine(model)
        let baseFile = fixture.directory.appendingPathComponent("compose.json")
        try model.data().write(to: baseFile)
        try await base.run(.up(wait: false))
        model["services"]["extra"] = follower
        let expanded = try engine(model)
        try await expanded.run(.up(wait: false))
        let ids = try await expanded.listContainers(all: true).map(\.id)
        #expect(ids.count == 3)
        try await expectComposeFailure(409, containing: "--remove-orphans") { try await base.run(.downWithVolumes) }
        let states = try JSON.decode(Data(contentsOf: fixture.directory.appendingPathComponent("states.json")))
        #expect(states.object.values.allSatisfy { $0 == "running" })
        // Exercise a response lost after the host detached this follower. A retry must finish
        // removing the same receipts, tear down the worker, and release its image pins.
        try Data().write(to: fixture.directory.appendingPathComponent("lose-remove-follower"))
        await #expect(throws: APIError.self) { try await base.run(.downRemovingOrphans(volumes: true)) }
        try await base.run(.downRemovingOrphans(volumes: true))
        for id in ids { _ = try await fixture.request("GET", "/containers/" + id + "/json", status: 404) }
        _ = try await fixture.request("GET", "/networks/cold_back", status: 404)
        _ = try await fixture.request("GET", "/volumes/cold_data", status: 404)
        let files = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
        #expect(!files.contains("plan.json") && !files.contains { $0.hasPrefix("pin-") })
        if let binary = try? executablePath("docker-compose") {
            // Upstream Compose can report success after the Engine rejects removal of a
            // namespace owner. DockAir's down must also recover a partially removed group.
            try await base.run(.up(wait: false))
            try await expanded.run(.up(wait: false))
            let config = fixture.directory.appendingPathComponent("docker-config")
            try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
            let compose = ProcessRunner(
                binary: binary,
                environment: [
                    "DOCKER_CONFIG": config.path, "DOCKER_HOST": "unix://" + socket,
                    "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
                ])
            let result = try await compose.run([
                "-p", "cold", "-f", baseFile.path, "down", "--remove-orphans", "--volumes",
            ])
            if result.code != 0 {
                // Compose 5.8.0 reports the owner removed and then fails on the network's active endpoint.
                let report = String(decoding: result.stderr, as: UTF8.self)
                try #require(report.contains("cold-db-1 Removed") && report.contains("active endpoints"), "\(report)")
                #expect(try await expanded.listContainers(all: true).map(\.service) == ["db"])
            }
            try await base.run(.downRemovingOrphans(volumes: true))
            #expect(try await expanded.listContainers(all: true).isEmpty)
            #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("plan.json").path))
        }
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

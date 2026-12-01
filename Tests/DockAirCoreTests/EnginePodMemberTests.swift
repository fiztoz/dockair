import Foundation
import Testing

@testable import DockAirCore

private let engineMemberID = String(repeating: "a", count: 64)
private let engineOwnerID = String(repeating: "b", count: 64)

private func engineNetwork(_ name: String, _ key: String) -> JSON {
    [
        "Id": .string("id-" + name), "Name": .string(name),
        "Labels": ["com.docker.compose.project": "example", "com.docker.compose.network": .string(key)],
    ]
}

private var engineMemberRequest: JSON {
    [
        "Image": "local/postgres:17", "Env": ["unset", "value=", "value=overridden=again"],
        "Labels": [
            "com.docker.compose.project": "example", "com.docker.compose.service": "db",
            "com.docker.compose.container-number": "1", "com.docker.compose.oneoff": "False",
            "com.docker.compose.config-hash": .string(String(repeating: "1", count: 64)),
            "devcontainer.config_file": "/must/not/read/devcontainer.json",
        ],
        "AttachStdout": true, "AttachStderr": true,
        "HostConfig": [
            "Init": true, "NetworkMode": "example_main",
            "PortBindings": ["5432/tcp": [["HostIp": "", "HostPort": ""]]],
            "LogConfig": ["Type": "", "Config": nil], "ConsoleSize": [0, 0], "MaskedPaths": nil, "ReadonlyPaths": nil,
            "Binds": ["/private/tmp:/workspace:ro,cached"],
            "Mounts": [
                ["Type": "volume", "Source": "example_data", "Target": "/db", "VolumeOptions": ["NoCopy": true]]
            ],
            "RestartPolicy": ["Name": "unless-stopped"],
        ],
        "NetworkingConfig": [
            "EndpointsConfig": [
                "also": ["Aliases": ["db", "db-secondary"]],
                "id-example_main": ["NetworkID": "id-example_main", "Aliases": ["db", "example-db-1"]],
            ]
        ],
    ]
}

private let engineMemberImage: JSON = [
    "Entrypoint": ["/boot"], "Cmd": ["server"], "Env": ["unset=image", "other=still-here"], "User": "999:999",
    "WorkingDir": "/srv", "ExposedPorts": ["5432/tcp": [:]], "Volumes": ["/db": [:], "/data": [:]],
    "StopSignal": "SIGINT",
]

private func engineMember(
    _ config: JSON, id: String = engineMemberID, image: JSON = engineMemberImage, inherited: [String: String] = [:],
    extraVolumes: [String] = []
) throws -> EnginePodMember {
    var volumes: [String: JSON] = [
        "example_data": [
            "Name": "example_data",
            "Labels": ["com.docker.compose.volume": "data", "com.docker.compose.project": "example"],
        ]
    ]
    for name in extraVolumes {
        volumes[name] = [
            "Name": .string(name),
            "Labels": ["com.docker.compose.volume": .string(name), "com.docker.compose.project": "example"],
        ]
    }
    return try EnginePodMember(
        configuration: config, containerName: "example-db-1", containerID: id, project: "example", imageConfig: image,
        platform: "linux/arm64",
        networks: [
            "id-example_main": engineNetwork("example_main", "main"), "id-also": engineNetwork("also", "secondary"),
        ],
        volumes: volumes, namespaceOwners: [engineOwnerID: "db", "example-db-1": "db"], inheritedAnonymous: inherited)
}

@Test func enginePodMemberProjectsWireCreateWithImageMetadataAndPrimaryNetwork() throws {
    let result = try engineMember(engineMemberRequest)
    #expect(result.service == "db")
    #expect(result.member["entrypoint"] == ["/boot"] && result.member["command"] == ["server"])
    #expect(result.member["environment"].object["unset"] == JSON.null)
    #expect(result.member["environment"]["value"] == "overridden=again")
    #expect(result.configuration["Env"].strings.contains("other=still-here"))
    #expect(result.member["user"] == "999:999" && result.member["workingDir"] == "/srv")
    #expect(result.member["stopSignal"] == "SIGINT" && result.member["initProcess"] == true)
    #expect(result.member["labels"]["devcontainer.config_file"] == "/must/not/read/devcontainer.json")
    #expect(result.networkKeys == ["example_main": "main", "also": "secondary"])
    #expect(result.member["networkAttachments"].array.map { $0["name"] } == ["example_main", "also"])
    #expect(result.member["networkAttachments"].array[1]["aliases"] == ["db", "db-secondary"])
    #expect(result.member["ports"] == [["target": 5432, "published": 0, "protocol": "tcp", "hostIP": "0.0.0.0"]])
    let byTarget = Dictionary(
        uniqueKeysWithValues: result.member["mounts"].array.map { ($0["destination"].string, $0) })
    #expect(byTarget["/workspace"]?["readOnly"] == true && byTarget["/workspace"]?["type"] == "bind")
    #expect(byTarget["/db"]?["source"] == "example_data" && byTarget["/db"]?["noCopy"] == true)
    let anonymous = try #require(result.anonymousVolumeNames["/data"])
    #expect(anonymous.count == 64 && byTarget["/data"]?["source"].string == anonymous)
    #expect(try engineMember(engineMemberRequest).anonymousVolumeNames == result.anonymousVolumeNames)
    #expect(
        try engineMember(engineMemberRequest, id: engineOwnerID).anonymousVolumeNames != result.anonymousVolumeNames)
    #expect(
        try engineMember(engineMemberRequest, id: engineOwnerID, inherited: result.anonymousVolumeNames)
            .anonymousVolumeNames == result.anonymousVolumeNames)
}

@Test func enginePodMemberTranslatesDevContainerEntrypointOnSharedNamespace() throws {
    var request = engineMemberRequest
    request["Labels"]["com.docker.compose.service"] = "app"
    request["HostConfig"] = [
        "NetworkMode": .string("container:" + engineOwnerID), "Binds": ["/private/tmp:/workspaces/example:cached"],
    ]
    request["NetworkingConfig"] = nil
    request["Entrypoint"] = ["/bin/sh", "-c", "echo Container started; exec \"$@\"", "-"]
    request["Cmd"] = ["sleep", "infinity"]
    let result = try engineMember(request)
    #expect(result.member["namespaceOwner"] == "db" && result.member["networkAttachments"] == .null)
    #expect(result.member["entrypoint"] == request["Entrypoint"] && result.member["command"] == ["sleep", "infinity"])
    request["HostConfig"]["NetworkMode"] = "container:other-project"
    #expect(throws: APIError.self) { try engineMember(request) }
}

@Test func enginePodDirectoryBindConsistencyMatchesStock() throws {
    for hint in ["", "cached", "delegated"] {
        for readOnly in [false, true] {
            var request = engineMemberRequest
            request["HostConfig"]["Binds"] = []
            request["HostConfig"]["Mounts"] = [
                [
                    "Type": "bind", "Source": "/private/tmp", "Target": "/workspace",
                    "Consistency": .string(hint), "ReadOnly": .bool(readOnly),
                ]
            ]
            let result = try engineMember(request)
            #expect(
                result.member["mounts"].array.first { $0["destination"] == "/workspace" }?["readOnly"]
                    == .bool(readOnly))
            #expect(result.configuration["HostConfig"]["Mounts"].array[0]["Consistency"] == .string(hint))
            let mode = hint.isEmpty ? (readOnly ? "ro" : "rw") : (readOnly ? "ro," : "rw,") + hint
            request["HostConfig"]["Mounts"] = []
            request["HostConfig"]["Binds"] = .strings(["/private/tmp:/workspace:" + mode])
            let short = try engineMember(request)
            #expect(
                short.member["mounts"].array.first { $0["destination"] == "/workspace" }?["readOnly"] == .bool(readOnly)
            )
            #expect(short.configuration["HostConfig"]["Binds"].strings == ["/private/tmp:/workspace:" + mode])
        }
    }
    for hint in ["default", "consistent", "unknown"] {
        var request = engineMemberRequest
        request["HostConfig"]["Binds"] = []
        request["HostConfig"]["Mounts"] = [
            ["Type": "bind", "Source": "/private/tmp", "Target": "/workspace", "Consistency": .string(hint)]
        ]
        do {
            _ = try engineMember(request)
            Issue.record("accepted \(hint)")
        } catch let error as APIError {
            #expect(error.status == 501)
            if hint != "unknown" { #expect(error.message.contains("immediate host/guest consistency")) }
        }
    }
    var omitted = engineMemberRequest
    omitted["HostConfig"]["Binds"] = []
    omitted["HostConfig"]["Mounts"] = [["Type": "bind", "Source": "/private/tmp", "Target": "/workspace"]]
    #expect(try engineMember(omitted).member["mounts"].array.contains { $0["destination"] == "/workspace" })
    for mode in ["consistent", "default", "cached,delegated", "ro,rw,delegated", "delegated,delegated"] {
        var request = engineMemberRequest
        request["HostConfig"]["Binds"] = .strings(["/private/tmp:/workspace:" + mode])
        do {
            _ = try engineMember(request)
            Issue.record("accepted \(mode)")
        } catch let error as APIError {
            #expect(error.status == 501)
            if mode == "consistent" { #expect(error.message.contains("immediate host/guest consistency")) }
        }
    }
}

@Test func enginePodMemberRejectsUnimplementedControlsAndMismatchedResources() throws {
    func rejects(_ modify: (inout JSON) -> Void) {
        var request = engineMemberRequest
        modify(&request)
        #expect(throws: APIError.self) { try engineMember(request) }
    }
    rejects { $0["HostConfig"]["Privileged"] = true }
    rejects { $0["HostConfig"]["ReadonlyPaths"] = [] }
    rejects { $0["HostConfig"]["SecurityOpt"] = ["no-new-privileges"] }
    rejects { $0["HostConfig"]["CapAdd"] = ["SYS_PTRACE", "SYS_ADMIN"] }
    rejects { $0["HostConfig"]["CapDrop"] = ["ALL"] }
    rejects { $0["HostConfig"]["SecurityOpt"] = ["seccomp=/tmp/custom.json"] }
    rejects { $0["HostConfig"]["SecurityOpt"] = ["seccomp=unconfined", "apparmor=unconfined"] }
    rejects { $0["HostConfig"]["NanoCpus"] = 2_000_000_000 }
    rejects { $0["Tty"] = true }
    rejects { $0["HostConfig"]["PortBindings"] = ["53/udp": [["HostPort": ""]]] }
    rejects { $0["Labels"]["com.docker.compose.container-number"] = "2" }
    rejects { $0["HostConfig"]["Binds"] = ["another-project:/other"] }
    rejects { $0["HostConfig"]["Binds"] = ["example_data:/db/child"] }
    rejects { $0["NetworkingConfig"]["EndpointsConfig"]["also"]["NetworkID"] = "id-other" }
    rejects { $0["HostConfig"]["NetworkMode"] = "missing" }
    rejects { $0["NetworkingConfig"]["EndpointsConfig"]["also"]["MacAddress"] = "02:00:00:00:00:ff" }
    rejects { $0["Healthcheck"] = ["Test": ["CMD-SHELL"]] }
}

@Test func enginePodMemberMergesImageHealthWithDockerOverrides() throws {
    var image = engineMemberImage
    image["Healthcheck"] = ["Test": ["CMD-SHELL", "pg_isready -U postgres"], "Interval": 10_000_000_000, "Retries": 5]
    image["Shell"] = ["/bin/bash", "-c"]
    var request = engineMemberRequest
    request["Healthcheck"] = ["Timeout": 5_000_000_000, "StartPeriod": 30_000_000_000]
    let config = try engineMember(request, image: image).configuration
    let options = try #require(HealthOptions(config))
    #expect(options.command == ["/bin/bash", "-c", "pg_isready -U postgres"])
    #expect(options.interval == 10_000_000_000 && options.timeout == 5_000_000_000)
    #expect(options.startPeriod == 30_000_000_000 && options.retries == 5)
    request["Healthcheck"] = ["Test": ["NONE"]]
    #expect(try HealthOptions(engineMember(request, image: image).configuration) == nil)
}

@Test func enginePodMemberDebuggerOptionsFollowExplicitDockerGrants() throws {
    for cap in [[], ["SYS_PTRACE"], ["cap_sys_ptrace"]] {
        for security in [[], ["seccomp=unconfined"], ["seccomp:unconfined"]] {
            var request = engineMemberRequest
            request["HostConfig"]["CapAdd"] = .strings(cap)
            request["HostConfig"]["SecurityOpt"] = .strings(security)
            let result = try engineMember(request)
            #expect(result.member["sysPtrace"] == (cap.isEmpty ? .null : true))
            #expect(result.member["seccompUnconfined"] == (security.isEmpty ? .null : true))
            #expect(result.configuration["HostConfig"]["CapAdd"].strings == cap)
            #expect(result.configuration["HostConfig"]["SecurityOpt"].strings == security)
            // Stock containers accept the same options: the guest has no seccomp filter.
            #expect(throws: Never.self) { try validateCreate(request) }
        }
    }
}

@Test func enginePodMemberOrdersNestedMountsShallowestFirstAndRejectsDuplicates() throws {
    // Postgres 18 declares VOLUME ["/var/lib/postgresql"] while Compose mounts /var/lib/postgresql/data.
    var pgImage = engineMemberImage
    pgImage["Volumes"] = ["/var/lib/postgresql": [:]]
    var pgRequest = engineMemberRequest
    pgRequest["HostConfig"]["Binds"] = []
    pgRequest["HostConfig"]["Mounts"] = [
        ["Type": "volume", "Source": "example_data", "Target": "/var/lib/postgresql/data"]
    ]
    let pg = try engineMember(pgRequest, image: pgImage)
    #expect(
        pg.member["mounts"].array.map { $0["destination"].string } == [
            "/var/lib/postgresql", "/var/lib/postgresql/data",
        ])
    #expect(pg.anonymousVolumeNames["/var/lib/postgresql"]?.count == 64)
    #expect(pg.member["mounts"].array[1]["source"] == "example_data")

    // Explicit parent and child in reverse order, plus a shallower unrelated path.
    var nested = engineMemberRequest
    nested["HostConfig"]["Binds"] = []
    nested["HostConfig"]["Mounts"] = [
        ["Type": "volume", "Source": "example_child", "Target": "/a/b/c"],
        ["Type": "volume", "Source": "example_parent", "Target": "/a/b"],
        ["Type": "volume", "Source": "example_data", "Target": "/z"],
    ]
    var noVolumes = engineMemberImage
    noVolumes["Volumes"] = [:]
    let ordered = try engineMember(nested, image: noVolumes, extraVolumes: ["example_parent", "example_child"])
    #expect(ordered.member["mounts"].array.map { $0["destination"].string } == ["/z", "/a/b", "/a/b/c"])

    // Sibling prefix lookalikes sort deterministically by depth then normalized destination.
    var siblings = engineMemberRequest
    siblings["HostConfig"]["Binds"] = []
    siblings["HostConfig"]["Mounts"] = [
        ["Type": "volume", "Source": "example_extra", "Target": "/var/lib/postgresql-extra"],
        ["Type": "volume", "Source": "example_child", "Target": "/var/lib/postgresql/data"],
        ["Type": "volume", "Source": "example_data", "Target": "/var/lib/postgresql"],
    ]
    let siblingResult = try engineMember(
        siblings, image: noVolumes, extraVolumes: ["example_extra", "example_child"])
    #expect(
        siblingResult.member["mounts"].array.map { $0["destination"].string } == [
            "/var/lib/postgresql", "/var/lib/postgresql-extra", "/var/lib/postgresql/data",
        ])

    // Exact duplicate destinations (including unnormalized trailing slash) remain rejected.
    for duplicateTarget in ["/db", "/db/"] {
        var duplicate = engineMemberRequest
        duplicate["HostConfig"]["Binds"] = []
        duplicate["HostConfig"]["Mounts"] = [
            ["Type": "volume", "Source": "example_data", "Target": "/db"],
            ["Type": "volume", "Source": "example_other", "Target": .string(duplicateTarget)],
        ]
        do {
            _ = try engineMember(duplicate, image: noVolumes, extraVolumes: ["example_other"])
            Issue.record("accepted duplicate destination \(duplicateTarget)")
        } catch let error as APIError {
            #expect(error.status == 400)
        }
    }
}

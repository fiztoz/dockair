import Foundation
import Testing

@testable import DockAirCore

/// The normalized `docker compose config --format json` shape of one service.
private func settingsProject(_ fields: JSON, image: Bool = true) -> JSON {
    var service: JSON = ["network_mode": "none"]
    if image { service["image"] = "alpine" }
    for (key, value) in fields.object { service[key] = value }
    return ["name": "settings", "services": ["app": service]]
}

private func expectRejection(_ project: JSON, pod: Bool = false, containing text: String) {
    do {
        _ = try ComposeProject(config: project.data(), enginePodProject: pod ? "settings" : nil)
        Issue.record("accepted \(project)")
    } catch let error as APIError {
        #expect(error.status == 501 && error.message.contains(text), "\(project): \(error.message)")
    } catch {
        Issue.record("unexpected \(error)")
    }
}

/// Docker Compose 5.8.0 copies these fields into the Engine request (pkg/compose/create.go).
@Test func composeEngineSettingsBuildTheRequestDockerComposeSends() throws {
    let service: JSON = [
        "annotations": ["com.example.a": "1"], "cgroup": "host", "cgroup_parent": "m-executor", "cpu_count": 2,
        "cpu_percent": 50, "cpu_period": 100_000, "cpu_quota": 50_000, "cpu_rt_period": 11_000,
        "cpu_rt_runtime": 11_000, "cpu_shares": 512, "cpuset": "0,1", "device_cgroup_rules": ["c 1:3 mr"],
        "devices": [
            ["source": "/dev/fuse", "target": "/dev/fuse", "permissions": "rwm"],
            ["source": "vendor.com/device=gpu", "target": "vendor.com/device=gpu", "permissions": "rwm"],
        ],
        "domainname": "example.com",
        "gpus": [["count": -1], ["driver": "nvidia", "capabilities": ["compute"], "device_ids": ["0"]]],
        "ipc": "host", "isolation": "hyperv",
        "logging": ["driver": "json-file", "options": ["max-size": "10m"]], "mem_reservation": "67108864",
        "mem_swappiness": "60", "memswap_limit": "-1", "oom_kill_disable": true, "oom_score_adj": 500,
        "pid": "host", "pids_limit": 100, "privileged": true, "runtime": "runc", "storage_opt": ["size": "1G"],
        "sysctls": ["net.core.somaxconn": "1024"], "userns_mode": "host", "uts": "host",
        "volumes_from": ["other"],
        "blkio_config": ["weight": 300, "device_read_bps": [["Path": "/dev/sda", "Rate": "12582912"]]],
    ]
    var body: JSON = [:]
    var host: JSON = [:]
    try composeEngineSettings(service, name: "app", body: &body, host: &host)
    #expect(body == ["Domainname": "example.com"])
    let expected: JSON = [
        "Annotations": ["com.example.a": "1"], "CgroupnsMode": "host", "CgroupParent": "m-executor",
        "CpuCount": 2, "CpuPercent": 5000, "CpuPeriod": 100_000, "CpuQuota": 50_000, "CpuRealtimePeriod": 11_000,
        "CpuRealtimeRuntime": 11_000, "CpuShares": 512, "CpusetCpus": "0,1", "DeviceCgroupRules": ["c 1:3 mr"],
        "Devices": [["PathOnHost": "/dev/fuse", "PathInContainer": "/dev/fuse", "CgroupPermissions": "rwm"]],
        "DeviceRequests": [
            ["Driver": "cdi", "DeviceIDs": ["vendor.com/device=gpu"]],
            ["Driver": nil, "Count": -1, "DeviceIDs": nil, "Capabilities": [["gpu"]], "Options": nil],
            [
                "Driver": "nvidia", "Count": nil, "DeviceIDs": ["0"], "Capabilities": [["compute", "gpu"]],
                "Options": nil,
            ],
        ],
        "IpcMode": "host", "Isolation": "hyperv", "LogConfig": ["Type": "json-file", "Config": ["max-size": "10m"]],
        "MemoryReservation": 67_108_864, "MemorySwappiness": 60, "MemorySwap": -1, "OomKillDisable": true,
        "OomScoreAdj": 500, "PidMode": "host", "PidsLimit": 100, "Privileged": true, "Runtime": "runc",
        "StorageOpt": ["size": "1G"], "Sysctls": ["net.core.somaxconn": "1024"], "UsernsMode": "host",
        "UTSMode": "host", "VolumesFrom": ["other"], "BlkioWeight": 300,
        "BlkioDeviceReadBps": [["Path": "/dev/sda", "Rate": 12_582_912]],
    ]
    #expect(host == expected)

    // Absent fields add nothing, so earlier projects keep their stored configuration hash.
    var emptyBody: JSON = [:]
    var emptyHost: JSON = [:]
    let plain: JSON = ["image": "alpine", "privileged": false]
    try composeEngineSettings(plain, name: "app", body: &emptyBody, host: &emptyHost)
    #expect(emptyBody == [:] && emptyHost == [:])

    // deploy.resources, already written by composeResourceLimits, overrides the service fields
    // as Compose's setLimits and setReservations do.
    var deployedBody: JSON = [:]
    var deployedHost: JSON = ["PidsLimit": 50, "MemoryReservation": 2_097_152]
    let overridden: JSON = ["image": "alpine", "pids_limit": 20, "mem_reservation": "1048576"]
    try composeEngineSettings(overridden, name: "app", body: &deployedBody, host: &deployedHost)
    #expect(deployedHost == ["PidsLimit": 50, "MemoryReservation": 2_097_152])
}

@Test func composeEngineSettingsAcceptWhatDockAirHonorsAndExplainTheRest() throws {
    let accepted: [JSON] = [
        ["cgroup": "private"], ["ipc": "private"], ["ipc": "shareable"], ["isolation": "default"],
        ["isolation": "Default"], ["userns_mode": "host"], ["pids_limit": -1], ["oom_kill_disable": false],
        ["oom_score_adj": 0], ["mem_swappiness": "-1"], ["memswap_limit": "-1"],
        ["mem_limit": "536870912", "memswap_limit": "536870912"], ["privileged": true],
        ["logging": ["driver": "json-file", "options": ["max-size": "10m"]]],
        ["security_opt": ["no-new-privileges:true"]], ["attach": false], ["use_api_socket": false],
        ["pull_policy": "refresh", "pull_refresh_after": "3h"],
        ["deploy": ["resources": ["limits": ["pids": -1], "reservations": ["cpus": .number(0.25), "pids": 10]]]],
    ]
    for fields in accepted {
        let project = try ComposeProject(config: settingsProject(fields).data())
        #expect(project.services.count == 1, "\(fields)")
    }
    let privileged = try ComposeProject(config: settingsProject(["privileged": true]).data())
    #expect(privileged.services[0].config["HostConfig"]["Privileged"] == true)
    let swarmOnly = try ComposeProject(
        config: settingsProject(["deploy": ["resources": ["reservations": ["cpus": .number(0.25)]]]]).data())
    #expect(swarmOnly.services[0].config["HostConfig"] == ["NetworkMode": "none"])

    for (fields, text): (JSON, String) in [
        (["annotations": ["a": "b"]], "OCI runtime annotations"),
        (["blkio_config": ["weight": 300]], "block I/O weights"),
        (["cgroup": "host"], "cgroup namespace mode host"), (["cgroup_parent": "p"], "a parent cgroup"),
        (["cpu_count": 2], "Windows CPU count"), (["cpu_percent": 50], "Windows CPU percent"),
        (["cpu_period": 100_000], "CFS CPU periods"), (["cpu_quota": 50_000], "CFS CPU quotas"),
        (["cpu_rt_runtime": 1], "real-time CPU scheduling"),
        (["cpu_shares": 512], "CPU shares (limit a container to whole vCPUs instead)"),
        (["cpuset": "0"], "CPU pinning"), (["device_cgroup_rules": ["c 1:3 mr"]], "device cgroup rules"),
        (["devices": [["source": "/dev/fuse", "target": "/dev/fuse"]]], "host devices"),
        (["domainname": "example.com"], "container domain names"),
        (["gpus": [["count": -1]]], "device requests such as GPUs"), (["ipc": "host"], "IPC mode host"),
        (["isolation": "process"], "isolation mode process"), (["mem_reservation": "67108864"], "memory reservations"),
        (["mem_swappiness": "60"], "memory swappiness"), (["memswap_limit": "1073741824"], "swap space"),
        (["oom_kill_disable": true], "disabling the OOM killer"), (["oom_score_adj": 500], "OOM score adjustment"),
        (["pid": "host"], "sharing a PID namespace"), (["pids_limit": 100], "process count limits"),
        (["runtime": "runc"], "alternative container runtimes"), (["storage_opt": ["size": "1G"]], "storage driver"),
        (["sysctls": ["net.core.somaxconn": "1024"]], "kernel parameters"),
        (["userns_mode": "private"], "user namespace mode private"), (["uts": "host"], "host UTS namespace"),
        (["volumes_from": ["other"]], "volumes from another container"),
        (["security_opt": ["apparmor=docker-default"]], "security option"),
        (["logging": ["driver": "local"]], "logging driver local"),
        (["deploy": ["resources": ["limits": ["pids": 50]]]], "process count limits"),
        (["deploy": ["resources": ["reservations": ["memory": "67108864"]]]], "memory reservations"),
        (
            ["deploy": ["resources": ["reservations": ["devices": [["capabilities": ["gpu"], "count": 1]]]]]],
            "device requests such as GPUs"
        ),
        (["umask": 18], "Docker Engine 29.8"), (["models": ["llm": [:]]], "Docker Model Runner"),
        (["credential_spec": ["file": "spec.json"]], "Windows container setting"),
        (["pre_start": [["image": "alpine", "command": ["true"]]]], "service_completed_successfully"),
        (["use_api_socket": true], "bind-mount /var/run/docker.sock instead"),
        (["external_links": ["redis_1"]], "outside the project"),
    ] {
        expectRejection(settingsProject(fields), containing: text)
    }
    // Compose emits a provider service without an image.
    expectRejection(
        settingsProject(["provider": ["type": "example"]], image: false), containing: "Compose provider plugin")
}

@Test func composeEngineSettingsOnThePodBackendFailBeforeCreatingResources() throws {
    _ = try ComposeProject(config: settingsProject([:]).data(), enginePodProject: "settings")
    expectRejection(settingsProject(["privileged": true]), pod: true, containing: "option Privileged")
    expectRejection(settingsProject(["cpu_shares": 512]), pod: true, containing: "CPU shares")
    do {
        _ = try ComposeProject(config: settingsProject(["cpu_shares": 512]).data(), enginePodProject: "settings")
    } catch let error as APIError {
        #expect(!error.message.contains("vCPU"), "the stock hint does not apply to pods: \(error.message)")
    }
}

/// The Docker CLI reaches the same gateway table as Compose.
@Test func gatewayExplainsHostSettingsItCannotHonorAndAcceptsDefaults() throws {
    func create(_ host: JSON) throws { try validateCreate(["Image": "alpine:3.22", "HostConfig": host]) }
    // The Docker CLI sends these keys with zero values on every run.
    try create([
        "CpuShares": 0, "CpuPeriod": 0, "CpuQuota": 0, "CpusetCpus": "", "BlkioWeight": 0, "Devices": [],
        "DeviceCgroupRules": nil, "DeviceRequests": nil, "MemoryReservation": 0, "MemorySwap": 0,
        "OomKillDisable": false, "PidsLimit": nil, "Sysctls": nil, "IpcMode": "", "PidMode": "", "UTSMode": "",
        "UsernsMode": "", "CgroupnsMode": "", "Isolation": "", "Runtime": "", "VolumesFrom": nil,
    ])
    for host: JSON in [
        ["CgroupnsMode": "private"], ["IpcMode": "private"], ["IpcMode": "shareable"], ["Isolation": "default"],
        ["Isolation": "DEFAULT"], ["UsernsMode": "host"], ["PidsLimit": -1], ["PidsLimit": 0], ["MemorySwap": -1],
        ["Memory": 536_870_912, "MemorySwap": 536_870_912],
    ] {
        try create(host)
    }
    for (host, text): (JSON, String) in [
        (["CpuShares": 512], "CPU shares (limit a container to whole vCPUs instead)"),
        (["IpcMode": "host"], "IPC mode host"), (["IpcMode": "container:db"], "IPC mode container:db"),
        (["PidsLimit": 64], "process count limits"), (["UsernsMode": "private"], "user namespace mode private"),
        (["Sysctls": ["net.core.somaxconn": "1024"]], "kernel parameters (sysctls)"),
        (["Devices": [["PathOnHost": "/dev/fuse"]]], "host devices"),
        (["Memory": 536_870_912, "MemorySwap": 1_073_741_824], "swap space"),
        (["CgroupnsMode": "host"], "cgroup namespace mode host"), (["VolumesFrom": ["db"]], "volumes from"),
    ] {
        do {
            try create(host)
            Issue.record("accepted \(host)")
        } catch let error as APIError {
            #expect(error.status == 501 && error.message.contains(text), "\(host): \(error.message)")
        }
    }
    #expect(throws: APIError.self) { try create(["IpcMode": 7]) }
}

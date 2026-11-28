import Foundation

/// Service fields Docker Compose 5.8.0 copies into the Engine create request
/// (pkg/compose/create.go getCreateConfigs and getDeployResources). DockAir sends the same
/// request, so the gateway decides support for DockAir Compose and the Docker CLI alike, before
/// any project resource exists. Only fields that are present are written, which keeps the stored
/// hash of projects created before these fields were recognized unchanged.
func composeEngineSettings(_ service: JSON, name: String, body: inout JSON, host: inout JSON) throws {
    try validateTypes(
        service,
        strings: [
            "cgroup", "cgroup_parent", "cpuset", "domainname", "ipc", "isolation", "pid", "runtime", "userns_mode",
            "uts", "mem_reservation", "memswap_limit", "mem_swappiness", "pull_refresh_after",
        ],
        bools: ["privileged", "oom_kill_disable", "attach", "use_api_socket"],
        ints: [
            "cpu_count", "cpu_period", "cpu_quota", "cpu_rt_period", "cpu_rt_runtime", "cpu_shares", "oom_score_adj",
            "pids_limit",
        ],
        arrays: ["devices", "gpus", "pre_start"],
        maps: ["annotations", "blkio_config", "logging", "storage_opt", "sysctls"],
        stringArrays: ["device_cgroup_rules", "volumes_from", "external_links"])
    if service["domainname"] != .null { body["Domainname"] = service["domainname"] }
    // Compose applies the service fields first and then deploy.resources, whose limits and
    // reservations composeResourceLimits has already written.
    let deployPidsLimit = host["PidsLimit"]
    for (key, field) in [
        ("annotations", "Annotations"), ("cgroup", "CgroupnsMode"), ("ipc", "IpcMode"), ("pid", "PidMode"),
        ("uts", "UTSMode"), ("userns_mode", "UsernsMode"), ("isolation", "Isolation"), ("runtime", "Runtime"),
        ("sysctls", "Sysctls"), ("storage_opt", "StorageOpt"), ("volumes_from", "VolumesFrom"),
        ("oom_score_adj", "OomScoreAdj"), ("cgroup_parent", "CgroupParent"), ("oom_kill_disable", "OomKillDisable"),
        ("cpu_count", "CpuCount"), ("cpu_period", "CpuPeriod"), ("cpu_quota", "CpuQuota"),
        ("cpu_rt_period", "CpuRealtimePeriod"), ("cpu_rt_runtime", "CpuRealtimeRuntime"), ("cpu_shares", "CpuShares"),
        ("cpuset", "CpusetCpus"), ("device_cgroup_rules", "DeviceCgroupRules"), ("pids_limit", "PidsLimit"),
    ]
    where service[key] != .null {
        host[field] = service[key]
    }
    if deployPidsLimit != .null { host["PidsLimit"] = deployPidsLimit }
    if service["privileged"].bool { host["Privileged"] = true }
    switch service["cpu_percent"] {
    case .null: break
    // Compose scales the percentage by 100 before sending it.
    case .integer(let percent): host["CpuPercent"] = .integer(percent * 100)
    case .number(let percent): host["CpuPercent"] = .integer(Int64(percent * 100))
    default: throw invalid("Compose cpu_percent for service \(name) must be a number")
    }
    if service["mem_reservation"] != .null, host["MemoryReservation"] == .null {
        host["MemoryReservation"] = try composeByteCount(service["mem_reservation"], field: "memory reservation")
    }
    if service["memswap_limit"] != .null {
        let swap = service["memswap_limit"]
        host["MemorySwap"] = swap.string == "-1" ? .integer(-1) : try composeByteCount(swap, field: "memswap limit")
    }
    if service["mem_swappiness"] != .null {
        guard let swappiness = Int64(service["mem_swappiness"].string) else {
            throw invalid("Compose mem_swappiness for service \(name) must be an integer")
        }
        // Compose leaves zero out of the request.
        if swappiness != 0 { host["MemorySwappiness"] = .integer(swappiness) }
    }
    if service["logging"] != .null {
        let logging = service["logging"]
        try composeFields(logging, ["driver", "options"], at: "service \(name) logging")
        try validateTypes(logging, strings: ["driver"], maps: ["options"])
        host["LogConfig"] = ["Type": logging["driver"], "Config": logging["options"]]
    }
    if service["blkio_config"] != .null { try composeBlkioSettings(service["blkio_config"], name: name, host: &host) }
    var devices: [JSON] = []
    var requests = host["DeviceRequests"].array
    var cdiNames: [JSON] = []
    for device in service["devices"].array {
        try composeFields(device, ["source", "target", "permissions"], at: "service \(name) device")
        let source = device["source"].string
        // A Container Device Interface name such as vendor.com/class=name becomes a CDI request.
        if source == device["target"].string, !source.hasPrefix("/"), source.contains("/"), source.contains("=") {
            cdiNames.append(device["source"])
            continue
        }
        devices.append([
            "PathOnHost": device["source"], "PathInContainer": device["target"],
            "CgroupPermissions": device["permissions"],
        ])
    }
    if !devices.isEmpty { host["Devices"] = .array(devices) }
    if !cdiNames.isEmpty { requests.append(["Driver": "cdi", "DeviceIDs": .array(cdiNames)]) }
    // Compose turns each GPU request into an Engine device request that adds the gpu capability.
    for gpu in service["gpus"].array {
        requests.append([
            "Driver": gpu["driver"], "Count": gpu["count"], "DeviceIDs": gpu["device_ids"],
            "Capabilities": [.array(gpu["capabilities"].array + ["gpu"])], "Options": gpu["options"],
        ])
    }
    if !requests.isEmpty { host["DeviceRequests"] = .array(requests) }
}

private func composeBlkioSettings(_ blkio: JSON, name: String, host: inout JSON) throws {
    let lists = [
        ("weight_device", "BlkioWeightDevice", "Weight"), ("device_read_bps", "BlkioDeviceReadBps", "Rate"),
        ("device_read_iops", "BlkioDeviceReadIOps", "Rate"), ("device_write_bps", "BlkioDeviceWriteBps", "Rate"),
        ("device_write_iops", "BlkioDeviceWriteIOps", "Rate"),
    ]
    try composeFields(blkio, Set(["weight"] + lists.map(\.0)), at: "service \(name) blkio_config")
    if blkio["weight"] != .null { host["BlkioWeight"] = blkio["weight"] }
    for (key, field, value) in lists where !blkio[key].array.isEmpty {
        host[field] = .array(
            blkio[key].array.map { entry in
                // Compose normalizes byte rates to decimal strings; the Engine takes integers.
                let amount = entry[value]
                return ["Path": entry["Path"], value: Int64(amount.string).map(JSON.integer) ?? amount]
            })
    }
}

/// Fields Docker Compose acts on in the client rather than in the Engine request. Checked before
/// other service validation: a provider service, for example, has no image to validate.
func rejectComposeClientFeatures(_ service: JSON, name: String) throws {
    // Compose 5.8 sends umask only to Docker Engine 29.8 or later; DockAir reports Engine 26.1.0.
    if service["umask"] != .null { throw unsupported("Compose umask, which requires Docker Engine 29.8 or later") }
    if service["models"] != .null { throw unsupported("Compose models, which need Docker Model Runner") }
    if service["provider"] != .null {
        throw unsupported("Compose provider services, which run a Compose provider plugin")
    }
    if service["credential_spec"] != .null { throw unsupported("Compose credential_spec, a Windows container setting") }
    if !service["pre_start"].array.isEmpty {
        throw unsupported(
            "Compose pre_start hooks, which share the service volumes through volumes_from; use a one-off service and "
                + "depends_on with condition service_completed_successfully")
    }
    if service["use_api_socket"].bool {
        throw unsupported(
            "Compose use_api_socket; bind-mount /var/run/docker.sock instead, which DockAir connects to its own "
                + "socket without injecting registry credentials")
    }
    if !service["external_links"].array.isEmpty {
        throw unsupported(
            "Compose external_links, which link containers outside the project; links must name services of the "
                + "same project and network")
    }
    // attach only selects the services a foreground up follows, and DockAir's up never follows
    // service output. Docker Compose 5.8.0 never reads pull_refresh_after: refresh always pulls.
}

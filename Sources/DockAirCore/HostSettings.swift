import Foundation

/// Engine HostConfig settings DockAir cannot honor, each named by the feature it requests, with
/// a hint that applies on the stock backend. Docker clients send many of these keys with zero
/// values, which pass. The Docker CLI and Docker Compose 5.8.0 (pkg/compose/create.go) reach
/// this table with the same requests.
private let unhonoredHostSettings: [(key: String, feature: String, stockHint: String)] = [
    ("Annotations", "OCI runtime annotations", ""),
    ("BlkioWeight", "block I/O weights", ""),
    ("BlkioWeightDevice", "block I/O weights", ""),
    ("BlkioDeviceReadBps", "block I/O throttling", ""),
    ("BlkioDeviceWriteBps", "block I/O throttling", ""),
    ("BlkioDeviceReadIOps", "block I/O throttling", ""),
    ("BlkioDeviceWriteIOps", "block I/O throttling", ""),
    ("CgroupParent", "a parent cgroup", ""),
    ("CpuCount", "Windows CPU count limits", wholeCPUHint),
    ("CpuPercent", "Windows CPU percent limits", wholeCPUHint),
    ("CpuPeriod", "CFS CPU periods", wholeCPUHint),
    ("CpuQuota", "CFS CPU quotas", wholeCPUHint),
    ("CpuRealtimePeriod", "real-time CPU scheduling", ""),
    ("CpuRealtimeRuntime", "real-time CPU scheduling", ""),
    ("CpuShares", "CPU shares", wholeCPUHint),
    ("CpusetCpus", "CPU pinning", ""),
    ("CpusetMems", "memory node pinning", ""),
    ("DeviceCgroupRules", "device cgroup rules", ""),
    ("DeviceRequests", "device requests such as GPUs", ""),
    ("Devices", "host devices", ""),
    ("MemoryReservation", "memory reservations", " (the memory limit fixes the container VM memory)"),
    ("OomKillDisable", "disabling the OOM killer", ""),
    ("OomScoreAdj", "OOM score adjustment", ""),
    ("PidMode", "sharing a PID namespace", ""),
    ("Runtime", "alternative container runtimes", ""),
    ("StorageOpt", "storage driver options", ""),
    ("Sysctls", "kernel parameters (sysctls)", ""),
    ("UTSMode", "sharing the host UTS namespace", ""),
    ("VolumesFrom", "volumes from another container", " (mount the same named volumes instead)"),
]
private let wholeCPUHint = " (limit a container to whole vCPUs instead)"

/// Rejects HostConfig settings DockAir cannot honor, with the reason. Values that only restate
/// what every DockAir container already has are accepted: a private cgroup namespace, a private
/// or shareable IPC namespace (nothing can join it), the host user namespace (Apple Container
/// creates no user namespace), the default isolation, no process limit (Moby treats zero and
/// negative limits as unlimited) and swap equal to the memory limit or unlimited (guests have no
/// swap device).
func validateHostSettingsDockAirHonors(_ host: JSON, enginePod: Bool = false) throws {
    try validateTypes(
        host, strings: ["CgroupnsMode", "IpcMode", "Isolation", "UsernsMode"], ints: ["PidsLimit", "MemorySwap"])
    let cgroup = host["CgroupnsMode"].string
    guard ["", "private"].contains(cgroup) else { throw unsupported("cgroup namespace mode \(cgroup)") }
    let ipc = host["IpcMode"].string
    guard ["", "private", "shareable"].contains(ipc) else { throw unsupported("IPC mode \(ipc)") }
    let userns = host["UsernsMode"].string
    guard ["", "host"].contains(userns) else { throw unsupported("user namespace mode \(userns)") }
    // Moby compares isolation names without case.
    let isolation = host["Isolation"].string
    guard ["", "default"].contains(isolation.lowercased()) else {
        throw unsupported("isolation mode \(isolation)")
    }
    guard host["PidsLimit"].int <= 0 else { throw unsupported("process count limits") }
    let swap = host["MemorySwap"].int
    guard swap == 0 || swap == -1 || (swap == host["Memory"].int) else {
        throw unsupported("swap space (container VMs have no swap device)")
    }
    for setting in unhonoredHostSettings where !host[setting.key].isEmpty {
        throw unsupported(setting.feature + (enginePod ? "" : setting.stockHint))
    }
}

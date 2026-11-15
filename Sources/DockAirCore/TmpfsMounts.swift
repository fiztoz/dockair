import Foundation

/// Every tmpfs a container asks for: `HostConfig.Tmpfs` (`--tmpfs`) and
/// `HostConfig.Mounts` entries of type `tmpfs` (`--mount type=tmpfs`, Compose's
/// long volume syntax), as Apple `tmpFs` flags `DESTINATION[:OPTIONS]`.
func tmpfsMounts(_ config: JSON) throws -> [String] {
    let host = config["HostConfig"]
    let flags = host["Tmpfs"].stringMap.sorted { $0.key < $1.key }.map {
        $0.key + ($0.value.isEmpty ? "" : ":" + $0.value)
    }
    return try flags
        + host["Mounts"].array.filter { $0["Type"] == "tmpfs" }.map { mount in
            let options = try tmpfsMountOptions(mount)
            return mount["Target"].string + (options.isEmpty ? "" : ":" + options)
        }
}

/// The guest paths every tmpfs covers.
func tmpfsTargets(_ config: JSON) -> [String] {
    Array(config["HostConfig"]["Tmpfs"].object.keys)
        + config["HostConfig"]["Mounts"].array.filter { $0["Type"] == "tmpfs" }.map(\.["Target"].string)
}

/// Moby's tmpfs mount validation and `ConvertTmpfsOptions` (v26.1.0
/// `volume/mounts/linux_parser.go` lines 113-122 and 368-409): no source or
/// bind/volume options, `ro` for a read-only mount, the mode in octal and the
/// size with the largest suffix that divides it.
func tmpfsMountOptions(_ mount: JSON) throws -> String {
    for field in ["Source", "BindOptions", "VolumeOptions"] where !mount[field].isEmpty {
        throw invalid("invalid mount config for type \"tmpfs\": field \(field) must not be specified")
    }
    let tmpfs = mount["TmpfsOptions"]
    try checkFields(tmpfs, allowed: ["SizeBytes", "Mode"])
    try validateTypes(tmpfs, ints: ["SizeBytes", "Mode"])
    let size = tmpfs["SizeBytes"].int
    let mode = tmpfs["Mode"].int
    guard size >= 0 else { throw invalid("tmpfs size cannot be negative") }
    guard (0...0o7777).contains(mode) else { throw invalid("tmpfs mode must be a permission mode") }
    var options: [String] = mount["ReadOnly"].bool ? ["ro"] : []
    if mode != 0 { options.append("mode=" + String(mode, radix: 8)) }
    if size != 0 {
        let suffix = [("g", Int64(1) << 30), ("m", Int64(1) << 20), ("k", Int64(1) << 10)].first { size % $0.1 == 0 }
        options.append("size=\(suffix.map { size / $0.1 } ?? size)\(suffix?.0 ?? "")")
    }
    return options.joined(separator: ",")
}

import SystemPackage

func composeMountTarget(_ path: String) throws -> String {
    let target = FilePath(path).lexicallyNormalized().string
    guard path.hasPrefix("/"), target != "/", !path.contains(where: { ":,\0".contains($0) }) else {
        throw invalid("invalid Compose mount target \(path)")
    }
    return target
}

func composeFilesystemOptions(_ service: JSON, host: inout JSON) throws {
    try validateTypes(service, strings: ["shm_size"], bools: ["read_only"], stringArrays: ["tmpfs"])
    if service["read_only"].bool { host["ReadonlyRootfs"] = true }
    if service["shm_size"] != .null { host["ShmSize"] = try composeByteCount(service["shm_size"], field: "shm_size") }
    var options: [String: String] = [:]
    var paths: [String: String] = [:]
    for declaration in service["tmpfs"].strings {
        // Compose 5.8 create.go splits once; a later declaration for the same destination wins.
        let parts = declaration.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard let destination = parts.first else { throw invalid("missing Compose tmpfs destination") }
        let path = String(destination)
        let target = try composeMountTarget(path)
        if let previous = paths.updateValue(path, forKey: target), previous != path {
            throw invalid("duplicate Compose tmpfs destination \(target)")
        }
        let flags = parts.count == 2 ? String(parts[1]) : ""
        guard !flags.contains("\0") else { throw invalid("invalid Compose tmpfs options") }
        options[target] = flags
    }
    if !options.isEmpty { host["Tmpfs"] = .strings(options) }
}

func composeTmpfsOptions(_ value: JSON) throws -> JSON {
    try composeFields(value, ["size", "mode"], at: "tmpfs mount options")
    try validateTypes(value, strings: ["size"], ints: ["mode"])
    var options: JSON = [:]
    if value["size"] != .null { options["SizeBytes"] = try composeByteCount(value["size"], field: "tmpfs.size") }
    if value["mode"] != .null { options["Mode"] = value["mode"] }
    return options
}

func composeByteCount(_ value: JSON, field: String) throws -> JSON {
    guard let bytes = Int64(value.string), bytes >= 0 else { throw invalid("invalid Compose \(field) byte count") }
    return .integer(bytes)
}

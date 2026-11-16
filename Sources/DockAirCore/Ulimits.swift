import Foundation

/// Apple's `Parser.ulimitNameToRlimit`; Docker also accepts `as`, which Apple does not.
private let nativeUlimitNames: Set<String> = [
    "core", "cpu", "data", "fsize", "locks", "memlock", "msgqueue", "nice", "nofile", "nproc", "rss", "rtprio",
    "rttime", "sigpending", "stack",
]

/// Docker's `HostConfig.Ulimits` (`{"Name", "Soft", "Hard"}`, with -1 for unlimited) as Apple's
/// `<type>=<soft>:<hard>` process rlimit flags.
func nativeUlimits(_ host: JSON) throws -> [String] {
    let value = host["Ulimits"]
    guard value != .null else { return [] }
    guard case .array(let items) = value else { throw invalid("Ulimits must be an array") }
    var seen: Set<String> = []
    return try items.map { item in
        try checkFields(item, allowed: ["Name", "Soft", "Hard"])
        try validateTypes(item, strings: ["Name"], ints: ["Soft", "Hard"])
        let name = item["Name"].string
        guard !name.isEmpty else { throw invalid("ulimit name is required") }
        guard nativeUlimitNames.contains(name) else { throw unsupported("ulimit \(name)") }
        guard seen.insert(name).inserted else { throw invalid("duplicate ulimit \(name)") }
        let soft = item["Soft"].int
        let hard = item["Hard"].int
        guard soft >= -1, hard >= -1 else { throw invalid("ulimit \(name) must be -1 (unlimited) or positive") }
        guard hard == -1 || (soft != -1 && soft <= hard) else {
            throw invalid("ulimit \(name) soft limit must be less than or equal to hard limit: \(soft) > \(hard)")
        }
        func text(_ limit: Int64) -> String { limit == -1 ? "unlimited" : String(limit) }
        return "\(name)=\(text(soft)):\(text(hard))"
    }
}

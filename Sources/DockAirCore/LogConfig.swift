import Foundation

/// The options Moby's json-file driver accepts (v26.1.0
/// `daemon/logger/jsonfilelog/jsonfilelog.go` lines 155-171).
let jsonFileLogOptions: Set = ["max-file", "max-size", "compress", "labels", "labels-regex", "env", "env-regex", "tag"]

/// DockAir's output journal and Apple's native combined log are both unrotated.
/// Accept the default json-file driver and disclose unsupported rotation options.
func validateLogConfig(_ log: JSON) throws {
    try checkFields(log, allowed: ["Type", "Config"])
    try validateTypes(log, strings: ["Type"], stringMaps: ["Config"])
    let driver = log["Type"].string
    guard driver.isEmpty || driver == "json-file" else { throw unsupported("logging driver \(driver)") }
    for key in log["Config"].object.keys.sorted() where !jsonFileLogOptions.contains(key) {
        throw invalid("unknown log opt '\(key)' for json-file log driver")
    }
}

/// The create warning for json-file options DockAir accepts but does not apply.
func logConfigWarning(_ log: JSON) -> String? {
    let keys = log["Config"].object.keys.sorted()
    guard !keys.isEmpty else { return nil }
    return
        "DockAir keeps unrotated container logs. Log options \(keys.joined(separator: ", ")) are not applied."
}

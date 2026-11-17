import Foundation

/// Apple's combined log has no per-line times. A lower bound at or before container creation
/// cannot exclude any guest output, so it is safe without inventing or dropping timestamps.
/// Later bounds remain unsupported, even when they predate a restart: native log retention
/// is not a per-line timestamp contract.
func validateLogSince(_ value: String, created: String) throws {
    if ["", "0", "false"].contains(value) { return }
    guard value.utf8.count <= 64,
        value.range(of: #"^[0-9]+(?:\.[0-9]{1,9})?$"#, options: .regularExpression) != nil,
        let creation = pruneCreationTime(created)
    else { throw unsupported("log option since (only Unix timestamps at or before container creation are supported)") }
    let since = try EventTimestamp.parse(value)
    let earliest = EventTimestamp(seconds: creation.seconds, nanoseconds: Int64(creation.nanoseconds))
    guard let since, since <= earliest else {
        throw unsupported("log option since after container creation")
    }
}

import Foundation

/// Docker list state selection, separate from the shared state projection.
/// An active status filter implies all states; an exit-code filter does not.
struct ContainerStateFilter: Sendable {
    private let statuses: Set<String>
    private let exitCodes: Set<Int>

    init(_ filters: [String: [String]]) throws {
        let valid: Set<String> = ["created", "restarting", "running", "removing", "paused", "exited", "dead"]
        statuses = Set(filters["status"] ?? [])
        for status in statuses.sorted() where !valid.contains(status) {
            throw invalid("invalid filter 'status=\(status)'")
        }
        exitCodes = try Set(
            (filters["exited"] ?? []).map { value in
                guard let code = Int(value) else {
                    throw invalid("invalid filter 'exited=\(value)': expected a signed integer")
                }
                return code
            })
    }

    var includesStopped: Bool { !statuses.isEmpty }

    /// The pod supervisor reports the exit of this member directly; there is
    /// no separate native VM observation to reconcile for that process.
    func matches(state: String, confirmedExit: Int32?) -> Bool {
        guard statuses.isEmpty || statuses.contains(state) else { return false }
        guard !exitCodes.isEmpty else { return true }
        return (state == "exited" || state == "dead") && confirmedExit.map { exitCodes.contains(Int($0)) } == true
    }

    func matches(_ record: ContainerRecord, native: JSON?, state: String) -> Bool {
        // Never match the inspect fallback (-1), never-started records or an
        // earlier run. A confirmed exit can precede native VM teardown, so use
        // the projected Docker state rather than the raw native running flag.
        var code = record.exitCode
        if record.observedStart?.isEmpty != false
            || (native != nil
                && (native?["configuration"]["labels"]["io.dockair.id"].string != record.id
                    || native?["status"]["startedDate"].optionalString != record.observedStart))
        {
            code = nil
        }
        return matches(state: state, confirmedExit: code)
    }
}

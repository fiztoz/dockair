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

    func matches(_ record: ContainerRecord, native: JSON?, state: String) -> Bool {
        guard statuses.isEmpty || statuses.contains(state) else { return false }
        guard !exitCodes.isEmpty else { return true }
        // Never match the inspect fallback (-1), never-started records or an
        // earlier run. A confirmed exit can precede native VM teardown, so use
        // the projected Docker state rather than the raw native running flag.
        guard state == "exited" || state == "dead",
            let code = record.exitCode, let started = record.observedStart, !started.isEmpty
        else { return false }
        if let native {
            guard native["configuration"]["labels"]["io.dockair.id"].string == record.id,
                native["status"]["startedDate"].optionalString == started
            else { return false }
        }
        return exitCodes.contains(Int(code))
    }
}

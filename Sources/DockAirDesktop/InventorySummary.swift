import Foundation

struct InventorySummary: Equatable, Sendable {
    let total: Int
    let running: Int
    let stopped: Int
    let other: Int

    init(_ machines: [Machine]) {
        total = machines.count
        running = machines.filter { $0.state == "running" }.count
        stopped = machines.filter { $0.state == "created" || $0.state == "exited" }.count
        other = total - running - stopped
    }

    static func matching(_ machines: [Machine], query: String) -> [Machine] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return machines }
        return machines.filter { machine in
            [machine.name, machine.image, machine.id].contains { value in
                value.range(of: needle, options: .caseInsensitive) != nil
            }
        }
    }
}

import ArgumentParser
import DockAirCore
import Foundation

struct Resources: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show memory and bundle disk usage for gateway-managed native containers.")
    @OptionGroup var options: CommonOptions
    @Flag(help: "Print the raw JSON response.") var json = false

    mutating func run() async throws {
        let response = try await requestDaemon(socket: options.socketPath, path: "/dockair/resources")
        guard response.status == 200 else {
            if response.status == 404 || response.status == 501 {
                throw ValidationError(
                    "this gateway does not support resources; check the socket and gateway version")
            }
            throw ValidationError(
                "gateway returned HTTP \(response.status): \(String(decoding: response.body, as: UTF8.self))")
        }
        if json {
            FileHandle.standardOutput.write(response.body)
            return
        }
        guard case .array(let containers) = try JSON.decode(response.body)["containers"] else {
            throw ValidationError("invalid resource report from the gateway")
        }
        let rows = containers.map { container in
            [
                container["name"].string.isEmpty ? "-" : container["name"].string,
                container["state"].string.isEmpty ? "-" : container["state"].string,
                formatMeasurement(container["memoryUsageBytes"]),
                formatMeasurement(container["memoryLimitBytes"]),
                formatMeasurement(container["diskBytes"]),
            ]
        }
        let headers = ["NAME", "STATE", "MEMORY", "LIMIT", "BUNDLE"]
        var widths = headers.map(\.count)
        for row in rows {
            for (index, cell) in row.enumerated() { widths[index] = max(widths[index], cell.count) }
        }
        print(formatRow(headers, widths))
        for row in rows { print(formatRow(row, widths)) }
        print("MEMORY = guest usage, BUNDLE = VM disk and logs, - = unavailable")
    }
}

private func formatRow(_ cells: [String], _ widths: [Int]) -> String {
    cells.enumerated().map { index, cell in
        index == cells.count - 1 ? cell : cell + String(repeating: " ", count: max(0, widths[index] - cell.count))
    }.joined(separator: "  ")
}

private func formatMeasurement(_ value: JSON) -> String {
    let bytes: Double
    switch value {
    case .integer(let number) where number >= 0: bytes = Double(number)
    case .number(let number) where number.isFinite && number >= 0: bytes = number
    default: return "-"
    }
    guard bytes > 0 else { return "0 B" }
    let units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB"]
    var scaled = bytes
    var unit = 0
    while scaled >= 1024, unit < units.count - 1 {
        scaled /= 1024
        unit += 1
    }
    if unit == 0 { return "\(Int(bytes)) B" }
    let number = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), scaled)
    return "\(number) \(units[unit])"
}

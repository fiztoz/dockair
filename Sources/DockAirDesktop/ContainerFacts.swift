import DockAirCore
import Foundation

struct ContainerFacts: Sendable {
    let fields: [String: String]

    init(data: Data, expectedID: String) throws {
        let rows = try JSON.decode(data).array
        guard expectedID.wholeMatch(of: /[a-f0-9]{64}/) != nil, rows.count == 1,
            let row = rows.first, row["Id"].string == expectedID
        else { throw APIError(409, "Container inspection did not match the selected ID.") }
        // Inspect includes environment, arguments and host mounts. Expose only the guest-facing subset.
        fields = [
            "Name": row["Name"].string, "Image": row["Image"].string, "Created": row["Created"].string,
            "State": row["State"]["Status"].string, "Network mode": row["HostConfig"]["NetworkMode"].string,
            "Networks": row["NetworkSettings"]["Networks"].object.keys.sorted().joined(separator: ", "),
            "Mount destinations": row["Mounts"].array.map { $0["Destination"].string }.sorted().joined(separator: ", "),
        ].filter { !$0.value.isEmpty }
    }
}

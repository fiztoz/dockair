import Foundation

/// Select a running service by its owned labels and attach by immutable ID, even if the
/// developer has moved or removed the Compose file since startup.
public func composeAttachTarget(socket: String, project: String, service: String, index: Int) async throws -> String {
    try checkName(project, limit: nil)
    try checkName(service, limit: nil)
    guard index >= 0 else { throw invalid("--index must be non-negative") }
    if try await composeEnginePodProject(socket: socket) == project {
        throw unsupported("attaching to the primary process of an Engine-managed pod service")
    }
    let labels = ["com.dockair.compose.project=" + project, "com.dockair.compose.service=" + service]
    var query = URLComponents()
    let filter: JSON = ["label": .strings(labels)]
    query.queryItems = [URLQueryItem(name: "filters", value: String(decoding: try filter.data(), as: UTF8.self))]
    let reply = try await requestDaemon(socket: socket, path: "/containers/json?" + (query.percentEncodedQuery ?? ""))
    guard reply.status == 200 else { throw APIError(reply.status, "Could not list running Compose containers") }
    return try composeAttachID(records: JSON.decode(reply.body).array, project: project, service: service, index: index)
}

func composeAttachID(records: [JSON], project: String, service: String, index: Int) throws -> String {
    var selected: (number: Int, id: String)?
    var oneOff: String?
    for row in records {
        let labels = row["Labels"]
        let id = row["Id"].string
        guard labels["com.dockair.compose.project"] == .string(project),
            labels["com.dockair.compose.service"] == .string(service),
            labels["com.dockair.compose.backend"] != "engine-pod", row["State"] == "running", !id.isEmpty
        else { continue }
        if isComposeOneOff(labels) {
            // One-offs have no replica number. Compose considers them only without an explicit index.
            if index == 0 && oneOff == nil { oneOff = id }
            continue
        }
        let number = try composeReplicaIndex(labels)
        let name = labels["com.dockair.compose.container-name"].optionalString ?? "\(project)-\(service)-\(number)"
        guard index == 0 || number == index, row["Names"].strings.contains("/" + name) else { continue }
        // An in-flight replacement has the same labels and a staging name until promotion.
        if let selected, selected.number <= number { continue }
        selected = (number, id)
    }
    guard let id = selected?.id ?? oneOff else { throw conflict("no running container for service " + service) }
    return id
}

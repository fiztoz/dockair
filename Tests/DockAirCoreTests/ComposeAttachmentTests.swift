import Testing

@testable import DockAirCore

@Test func composeAttachmentChoosesTheFirstRunningRegisteredReplicaBeforeOneOffs() throws {
    func row(_ name: String, index: String? = nil, oneOff: Bool = false, project: String = "work") -> JSON {
        var labels: JSON = ["com.dockair.compose.project": .string(project), "com.dockair.compose.service": "app"]
        if let index { labels["com.dockair.compose.replica"] = .string(index) }
        if oneOff { labels["com.docker.compose.oneoff"] = "True" }
        return ["Id": .string(name), "Names": .strings(["/" + name]), "State": "running", "Labels": labels]
    }
    var old = row("work-app-1")  // Singleton containers from older stores lack a replica label.
    old["State"] = "exited"
    let active = [
        row("manual-job", oneOff: true), row("other-app-1", project: "other"),
        row("work-app-2-next", index: "2"), row("work-app-10", index: "10"), old, row("work-app-2", index: "2"),
    ]
    func select(_ records: [JSON], _ index: Int = 0) throws -> String {
        try composeAttachID(records: records, project: "work", service: "app", index: index)
    }
    #expect(try select(active) == "work-app-2")
    #expect(try select(active, 10) == "work-app-10")
    #expect(throws: APIError.self) { try select(active, 1) }
    #expect(try select([active[0], old]) == "manual-job")
    #expect(throws: APIError.self) { try select([active[0], old], 1) }
    old["State"] = "running"
    #expect(try select(active + [old]) == "work-app-1")
    var custom = row("toolbox")
    custom["Labels"]["com.dockair.compose.container-name"] = "toolbox"
    #expect(try select([custom]) == "toolbox")
}

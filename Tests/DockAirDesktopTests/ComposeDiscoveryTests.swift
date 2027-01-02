import Foundation
import Testing

import struct DockAirCore.APIError

@testable import DockAirDesktop

@Suite("ComposeDiscovery")
struct ComposeDiscoveryTests {
    private static func makeLine(
        id: String,
        names: String,
        state: String = "running",
        status: String = "Up 1 minute",
        project: String,
        service: String,
        oneOff: String = "False",
        hash: String = String(repeating: "f", count: 64),
        number: String = "1",
        health: String = "",
        directory: String = "/Users/dev/project",
        files: String = "/Users/dev/project/compose.yaml"
    ) throws -> String {
        let record: [String: String] = [
            "ID": id,
            "Names": names,
            "State": state,
            "Status": status,
            "Project": project,
            "Service": service,
            "OneOff": oneOff,
            "Hash": hash,
            "Number": number,
            "Health": health,
            "Directory": directory,
            "Files": files,
        ]
        let encoded: Data = try JSONSerialization.data(withJSONObject: record)
        return String(decoding: encoded, as: UTF8.self)
    }

    private static func makeData(_ lines: [String]) -> Data {
        Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    @Test("Groups two projects with multiple services and replicas sorted by name")
    func groupsProjectsSortedByName() throws {
        let lines: [String] = [
            try Self.makeLine(
                id: String(repeating: "0", count: 63) + "1",
                names: "zeta-api-1",
                project: "zeta",
                service: "api",
                hash: String(repeating: "1", count: 64),
                number: "1",
                health: "healthy",
                directory: "/Users/dev/zeta",
                files: "/Users/dev/zeta/compose.yaml"
            ),
            try Self.makeLine(
                id: String(repeating: "0", count: 63) + "2",
                names: "alpha-web-1",
                project: "alpha",
                service: "web",
                hash: String(repeating: "2", count: 64),
                number: "1",
                health: "starting",
                directory: "/Users/dev/alpha",
                files: "/Users/dev/alpha/compose.yaml"
            ),
            try Self.makeLine(
                id: String(repeating: "0", count: 63) + "3",
                names: "alpha-web-2",
                project: "alpha",
                service: "web",
                hash: String(repeating: "3", count: 64),
                number: "2",
                health: "unhealthy",
                directory: "/Users/dev/alpha",
                files: "/Users/dev/alpha/compose.yaml"
            ),
            try Self.makeLine(
                id: String(repeating: "0", count: 63) + "4",
                names: "alpha-db-1",
                project: "alpha",
                service: "db",
                hash: String(repeating: "4", count: 64),
                number: "1",
                health: "",
                directory: "/Users/dev/alpha",
                files: "/Users/dev/alpha/compose.yaml"
            ),
        ]

        let projects: [ComposeProject] = try ComposeProject.parse(Self.makeData(lines))
        #expect(projects.map(\.name) == ["alpha", "zeta"])

        let alphaMembers: [String] = projects[0].members
            .map { "\($0.service):\($0.health)" }
            .sorted()
        #expect(alphaMembers == ["db:", "web:starting", "web:unhealthy"])

        let zetaMembers: [String] = projects[1].members
            .map { "\($0.service):\($0.health)" }
            .sorted()
        #expect(zetaMembers == ["api:healthy"])
    }

    @Test("Excludes True one-off containers")
    func excludesOneOffContainers() throws {
        let lines: [String] = [
            try Self.makeLine(
                id: String(repeating: "a", count: 64),
                names: "app-web-1",
                project: "app",
                service: "web",
                oneOff: "False",
                health: "healthy"
            ),
            try Self.makeLine(
                id: String(repeating: "b", count: 64),
                names: "app-web-run-1",
                project: "app",
                service: "web",
                oneOff: "True",
                health: ""
            ),
            try Self.makeLine(
                id: String(repeating: "c", count: 64),
                names: "standalone-cli-run-1",
                project: "standalone",
                service: "cli",
                oneOff: "True",
                health: ""
            ),
        ]

        let projects: [ComposeProject] = try ComposeProject.parse(Self.makeData(lines))
        #expect(projects.map(\.name) == ["app"])
        #expect(projects[0].members.count == 1)
        #expect(projects[0].members[0].service == "web")
        #expect(projects[0].members[0].health == "healthy")
    }

    @Test("Throws APIError on duplicate full IDs")
    func throwsOnDuplicateFullIDs() throws {
        let duplicateID: String = String(repeating: "d", count: 64)
        let lines: [String] = [
            try Self.makeLine(
                id: duplicateID,
                names: "app-web-1",
                project: "app",
                service: "web",
                number: "1"
            ),
            try Self.makeLine(
                id: duplicateID,
                names: "app-web-2",
                project: "app",
                service: "web",
                number: "2"
            ),
        ]

        let data: Data = Self.makeData(lines)
        #expect(throws: APIError.self) {
            _ = try ComposeProject.parse(data)
        }
    }

    @Test("Throws APIError on malformed short ID")
    func throwsOnMalformedShortID() throws {
        let lines: [String] = [
            try Self.makeLine(
                id: "deadbeef1234",
                names: "app-web-1",
                project: "app",
                service: "web"
            )
        ]

        let data: Data = Self.makeData(lines)
        #expect(throws: APIError.self) {
            _ = try ComposeProject.parse(data)
        }
    }
}

import Foundation
import Testing

@testable import DockAirCore

// docker compose -p networktest config --format json for v5.8.0's internal/e2e/fixtures/network-test.
private var podNetworkProject: JSON {
    [
        "name": "networktest",
        "networks": [
            "dbnet": ["name": "networktest_dbnet", "ipam": [:]], "servicenet": ["name": "microservices", "ipam": [:]],
            "closesnetworkname1": ["name": "closenamenet", "ipam": [:]],
            "closesnetworkname2": ["name": "closenamenet-2", "ipam": [:]],
        ],
        "services": [
            "db": [
                "image": "gtardif/sentences-db", "init": true,
                "networks": ["closesnetworkname1": nil, "closesnetworkname2": nil, "dbnet": nil],
            ],
            "mydb": [
                "image": "mariadb", "network_mode": "service:db", "environment": ["MYSQL_ALLOW_EMPTY_PASSWORD": "yes"],
                "depends_on": ["db": ["condition": "service_started", "restart": true, "required": true]],
            ],
            "web": [
                "image": "gtardif/sentences-web", "init": true, "labels": ["my-label": "test"],
                "ports": [["mode": "ingress", "target": 80, "protocol": "tcp"]], "networks": ["servicenet": nil],
            ],
            "words": [
                "image": "gtardif/sentences-api", "init": true, "networks": ["dbnet": nil, "servicenet": nil],
                "ports": [["mode": "ingress", "target": 8080, "protocol": "tcp"]],
            ],
        ],
    ]
}

private func podNetworkPlan(_ project: JSON) throws -> JSON {
    try ComposePodPlan(config: project.data(), cpus: 1, memoryMiB: 512, projectNetworking: true).configuration
}

@Test func composePodProjectNetworkingTranslatesAllFourUpstreamServices() throws {
    let plan = try podNetworkPlan(podNetworkProject)
    #expect(
        plan["projectNetworkKeys"] == [
            "closenamenet": "closesnetworkname1", "closenamenet-2": "closesnetworkname2", "microservices": "servicenet",
            "networktest_dbnet": "dbnet",
        ])
    #expect(
        plan["projectNetworks"].strings == ["closenamenet", "closenamenet-2", "microservices", "networktest_dbnet"])
    let members = plan["members"].array
    #expect(members.map { $0["name"].string } == ["db", "web", "words", "mydb"])
    #expect(members.map { $0["namespaceOwner"].string } == ["db", "web", "words", "db"])
    #expect(members.map { $0["initProcess"].bool } == [true, true, true, false])
    #expect(
        members[0]["networkAttachments"].array.map { $0["name"].string } == [
            "closenamenet", "closenamenet-2", "networktest_dbnet",
        ])
    #expect(members[0]["networkAttachments"].array.allSatisfy { $0["aliases"] == ["db", "networktest-db-1"] })
    #expect(members[0]["ports"] == [])
    #expect(members[1]["labels"] == ["my-label": "test"])
    #expect(members[1]["ports"] == [["target": 80, "protocol": "tcp", "hostIP": "0.0.0.0", "published": 0]])
    #expect(members[2]["networkAttachments"].array.map { $0["name"].string } == ["microservices", "networktest_dbnet"])
    #expect(members[2]["ports"] == [["target": 8080, "protocol": "tcp", "hostIP": "0.0.0.0", "published": 0]])
    #expect(members[3]["networkAttachments"] == .null && members[3]["ports"] == .null)
    #expect(members[3]["environment"] == ["MYSQL_ALLOW_EMPTY_PASSWORD": "yes"])
    #expect(throws: APIError.self) { try ComposePodPlan(config: podNetworkProject.data(), cpus: 1, memoryMiB: 512) }
}

@Test func composePodProjectNetworkingHonorsDependencyOrderScopedAliasesAndExplicitPort() throws {
    var project = podNetworkProject
    project["services"]["web"]["depends_on"] = ["words": ["condition": "service_started", "required": true]]
    project["services"]["words"]["networks"]["dbnet"] = ["aliases": ["API", "sql.api", "api"]]
    project["services"]["words"]["ports"] = [["target": 8080, "published": "18080", "host_ip": "127.0.0.1"]]
    let members = try podNetworkPlan(project)["members"].array
    #expect(members.map { $0["name"].string } == ["db", "words", "web", "mydb"])
    #expect(
        members[1]["networkAttachments"] == [
            ["name": "microservices", "aliases": ["networktest-words-1", "words"]],
            ["name": "networktest_dbnet", "aliases": ["api", "networktest-words-1", "sql.api", "words"]],
        ])
    #expect(members[1]["ports"] == [["target": 8080, "protocol": "tcp", "hostIP": "127.0.0.1", "published": 18080]])
}

@Test func composePodProjectNetworkingRejectsUnsupportedNetworkOwnershipAndPublication() throws {
    func rejects(_ text: String, _ modify: (inout JSON) -> Void) {
        var project = podNetworkProject
        modify(&project)
        do {
            _ = try podNetworkPlan(project)
            Issue.record("accepted a project that should have failed for \(text)")
        } catch {
            #expect(String(describing: error).contains(text))
        }
    }
    rejects("project-owned") { $0["networks"]["dbnet"]["external"] = true }
    rejects("IPAM") { $0["networks"]["dbnet"]["ipam"] = ["config": [["subnet": "10.11.0.0/24"]]] }
    rejects("duplicate case-insensitive") { $0["networks"]["servicenet"]["name"] = "closenamenet" }
    rejects("reserved Docker bridge ID") { $0["networks"]["servicenet"]["name"] = "DockAir-Default" }
    rejects("undeclared") { $0["services"]["db"]["networks"] = ["missing": nil] }
    rejects("owns its network namespace") { $0["services"]["mydb"]["network_mode"] = "service:missing" }
    rejects("owns its network namespace") { $0["services"]["db"]["network_mode"] = "service:mydb" }
    rejects("cannot attach networks or publish ports") { $0["services"]["mydb"]["ports"] = [["target": 1212]] }
    rejects("cannot attach networks or publish ports") { $0["services"]["mydb"]["networks"] = ["dbnet": nil] }
    rejects("dependency cycle") {
        $0["services"]["db"]["depends_on"] = ["mydb": ["condition": "service_started"]]
    }
    rejects("option ipv4_address") {
        $0["services"]["words"]["networks"]["dbnet"] = ["ipv4_address": "10.11.0.10"]
    }
    rejects("DNS alias") { $0["services"]["words"]["networks"]["dbnet"] = ["aliases": ["a..b"]] }
    rejects("128 unique DNS aliases") {
        $0["services"]["words"]["networks"]["dbnet"] = ["aliases": .strings((1...127).map { "alias-\($0)" })]
    }
    rejects("only TCP") { $0["services"]["web"]["ports"] = [["target": 80, "protocol": "udp"]] }
    rejects("non-IPv4") { $0["services"]["web"]["ports"] = [["target": 80, "host_ip": "::1"]] }
    rejects("only once") { $0["services"]["web"]["ports"] = [["target": 80], ["target": 80, "published": "5000"]] }
    rejects("overlapping") {
        $0["services"]["web"]["ports"] = [["target": 80, "published": "5000"]]
        $0["services"]["words"]["ports"] = [["target": 8080, "published": "5000", "host_ip": "127.0.0.1"]]
    }
}

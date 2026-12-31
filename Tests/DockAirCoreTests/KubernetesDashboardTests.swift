import Foundation
import Testing

@testable import DockAirCore

private actor DashboardProbe {
    private var uid = UUID()
    private(set) var logs = 0
    func query(_ args: [String]) throws -> Data {
        if args.first == "logs" {
            #expect(args == ["logs", "test", "-n", "default", "-c", "web", "--tail=200", "--limit-bytes=262144"])
            logs += 1
            uid = UUID()
            return Data("replacement output".utf8)
        }
        let pod: JSON = [
            "kind": "Pod", "metadata": ["name": "test", "namespace": "default", "uid": .string(uid.uuidString)],
            "spec": ["containers": [["name": "web"]]], "status": ["phase": "Running"],
        ]
        let list: JSON = ["kind": "List", "items": [pod]]
        return try JSONEncoder().encode(args[1] == "pods" ? list : pod)
    }
}

@Test func kubernetesDashboardRejectsPodReplacedDuringLogs() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let fixture = ClusterFixture()
    let original = fixture.client(directory)
    let empty = try await original.dashboardClusters()
    #expect(empty.isEmpty && !FileManager.default.fileExists(atPath: directory + "/k8s"))
    _ = try await original.run(createDev)
    let probe = DashboardProbe()
    var runtime = original.runtime
    runtime.kubectl = { args, input, id, root in
        #expect(input == nil && root == "/test/runtime")
        let expected = await fixture.id
        #expect(id == expected)
        return try await probe.query(args)
    }
    let client = Kubernetes(directory: directory, runtime: runtime)
    let clusters = try await client.dashboardClusters()
    let cluster = try #require(clusters.first)
    let pods = try await client.dashboardRows(cluster, kind: .pods)
    let pod = try #require(pods.first)
    await #expect(throws: APIError.self) { try await client.dashboardRows(cluster, kind: .pods, namespace: "--all") }
    await #expect(throws: APIError.self) { try await client.dashboardLogs(cluster, pod: pod, container: "other") }
    await #expect(throws: APIError.self) { try await client.dashboardLogs(cluster, pod: pod, container: "web") }
    #expect(await probe.logs == 1)
}

@Test func kubernetesDashboardRejectsRecreatedClusterBeforeRepair() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let fixture = ClusterFixture()
    let client = fixture.client(directory)
    _ = try await client.run(createDev)
    let clusters = try await client.dashboardClusters()
    let old = try #require(clusters.first)
    _ = try await client.run(.delete("dev"))
    _ = try await client.run(createDev)
    let current = try await client.dashboardClusters()
    #expect(current.first?.id != old.id)
    await fixture.setState("stopped")
    let before = await fixture.synced
    await #expect(throws: APIError.self) { try await client.dashboardDoctor(old, repair: true) }
    await #expect(throws: APIError.self) { try await client.dashboardRows(old, kind: .nodes) }
    #expect(await fixture.starts.isEmpty)
    #expect(await fixture.synced == before)
}

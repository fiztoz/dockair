import Foundation
import Testing

@testable import DockAirCore

private func pruneRequest(_ query: String) throws -> Request {
    try Request(method: "POST", uri: "/build/prune" + (query.isEmpty ? "" : "?" + query))
}

private func encoded(_ filters: JSON) throws -> String {
    try #require(
        String(decoding: filters.data(), as: UTF8.self).addingPercentEncoding(withAllowedCharacters: .alphanumerics))
}

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private let cacheRecords: JSON = [
    [
        "id": "first-record", "mutable": false, "inUse": false, "size": 4096,
        "createdAt": "2026-11-08T08:00:00Z", "lastUsedAt": "2026-11-08T09:00:00Z", "usageCount": 2,
        "parents": ["parent-a", "parent-b"], "description": "pulled from docker.io/library/alpine:3.22",
        "recordType": "regular", "shared": true,
    ],
    [
        "id": "second-record", "mutable": true, "inUse": true, "size": 1000,
        "createdAt": "2026-11-08T10:00:00Z", "lastUsedAt": nil, "usageCount": 1, "parents": nil,
        "description": "local source for context", "recordType": "source.local", "shared": false,
    ],
]

@Test func buildCachePruneTranslatesMobyOptions() throws {
    let cases: [(String, [String])] = [
        ("", []), ("all=1", ["--all"]), ("all=true", ["--all"]), ("all=%20TRUE", ["--all"]), ("all=0", []),
        ("all=no", []), ("all=none", []), ("all=", []),
        ("keep-storage=1500000", ["--keep-storage", "1.500000"]), ("keep-storage=0", []),
        ("keep-storage=-5", []),
        ("filters=" + (try encoded(["until": ["24h"]])), ["--keep-duration", "86400s"]),
        ("filters=" + (try encoded(["unused-for": ["2h"]])), ["--keep-duration", "7200s"]),
        ("filters=" + (try encoded(["until": ["1900000000"]])), []),
        ("filters=" + (try encoded(["until": []])), []),
        ("filters=" + (try encoded(["unused-for": [:]])), []),
        ("filters=" + (try encoded(["until": [], "unused-for": []])), []),
        ("filters=" + (try encoded(["until": [], "unused-for": ["2h"]])), ["--keep-duration", "7200s"]),
        ("filters=" + (try encoded(["until": ["2h"], "unused-for": []])), ["--keep-duration", "7200s"]),
        ("filters=" + (try encoded(["id": ["abc"]])), ["--filter", "id~=abc"]),
        (
            "filters=" + (try encoded(["inuse": ["true"], "type": ["regular"]])),
            ["--filter", "type==regular,inuse==true"]
        ),
        ("filters=" + (try encoded(["shared": [:], "private": []])), ["--filter", "shared,private"]),
        ("filters=" + (try encoded(["label": ["a=b"], "label!": ["c"]])), []),
        (
            "all=1&keep-storage=2000000&filters=" + (try encoded(["description": ["local source"]])),
            ["--all", "--keep-storage", "2.000000", "--filter", "description==local source"]
        ),
    ]
    for (query, expected) in cases {
        #expect(try buildCachePruneArguments(pruneRequest(query), now: now) == expected, "\(query)")
    }
    for query in [
        "keep-storage=abc", "keep-storage=1.5", "all=1&all=1", "force=1",
        "filters=" + (try encoded(["type": ["a", "b"]])),
        "filters=" + (try encoded(["until": ["1h"], "unused-for": ["1h"]])),
        "filters=" + (try encoded(["until": ["1h", "2h"]])), "filters=" + (try encoded(["unknown": ["x"]])),
        "filters=" + (try encoded(["id": "abc"])),
    ] {
        #expect(throws: APIError.self, "\(query)") { try buildCachePruneArguments(pruneRequest(query), now: now) }
    }
}

/// A positive sub-second retention period must not turn into an unrestricted prune.
@Test func buildCachePrunePreservesFractionalRetention() throws {
    let cases: [(Double, String, [String])] = [
        (1_800_000_000.5, "1800000000", ["--keep-duration", "0.500000000s"]),
        (1_800_000_000.75, "1800000000.5", ["--keep-duration", "0.250000000s"]),
        (1_800_000_000, "1799999999.5", ["--keep-duration", "0.500000000s"]),
        (1_800_000_000.125, "24h", ["--keep-duration", "86400.125000000s"]),
        (1_800_000_000, "1799999999.999999999", ["--keep-duration", "0.000000001s"]),
        (1_800_000_000.5, "1800000000.5", []),
        (1_800_000_000.5, "1800000000.75", []),
    ]
    for (reference, cutoff, expected) in cases {
        for field in ["until", "unused-for"] {
            let request = try pruneRequest("filters=" + encoded(.object([field: .strings([cutoff])])))
            #expect(
                try buildCachePruneArguments(request, now: Date(timeIntervalSince1970: reference)) == expected,
                "\(field)=\(cutoff), now=\(reference)")
        }
    }
}

@Test func dockerBuildCacheEntriesFollowAPIVersions() {
    let first = cacheRecords.array[0]
    let second = cacheRecords.array[1]
    let legacy = dockerBuildCacheEntry(first, apiMinor: 41)
    #expect(legacy["Parent"] == "parent-a" && legacy["Parents"] == .null)
    #expect(legacy["ID"] == "first-record" && legacy["Type"] == "regular" && legacy["Size"] == 4096)
    #expect(legacy["Shared"] == true && legacy["InUse"] == false && legacy["UsageCount"] == 2)
    let current = dockerBuildCacheEntry(first, apiMinor: 45)
    #expect(current["Parents"] == ["parent-a", "parent-b"] && current["Parent"] == .null)
    #expect(current["LastUsedAt"] == "2026-11-08T09:00:00Z")
    let bare = dockerBuildCacheEntry(second, apiMinor: 45)
    #expect(bare["Parents"] == .null && bare["Parent"] == .null && bare["LastUsedAt"] == .null)
    #expect(dockerBuildCacheEntry(second, apiMinor: 41)["Parent"] == .null)
}

@Test func buildCacheUsesTheRunningNativeBuilder() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    func get(_ uri: String) async throws -> JSON {
        let response = await gateway.handle(try Request(method: "GET", uri: uri))
        try #require(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
        return try JSON.decode(response.body)
    }
    func prune(_ query: String) async throws -> Response { await gateway.handle(try pruneRequest(query)) }

    // Without a running builder there is no reachable cache and nothing to prune.
    #expect(try await get("/v1.45/system/df?type=build-cache")["BuildCache"] == [])
    let idle = try await prune("all=1")
    #expect(idle.status == 200)
    #expect(try JSON.decode(idle.body) == ["CachesDeleted": [], "SpaceReclaimed": 0])
    #expect(await runtime.archiveRequests.isEmpty)

    await runtime.replaceSnapshot("buildkit", with: ["id": "buildkit", "status": ["state": "running"]])
    await runtime.buildCtlResult("du", data: try cacheRecords.data())
    let current = try await get("/v1.45/system/df?type=build-cache")
    #expect(current["BuildCache"].array.map { $0["ID"].string } == ["first-record", "second-record"])
    #expect(current["BuilderSize"] == .null)
    let legacy = try await get("/v1.41/system/df?type=build-cache")
    #expect(legacy["BuilderSize"] == 5096 && legacy["BuildCache"].array.first?["Parent"] == "parent-a")

    let deleted = Data(
        """
        {"id":"first-record","size":4096,"recordType":""}
        {"id":"second-record","size":1000,"recordType":""}

        """.utf8)
    await runtime.buildCtlResult("prune", data: deleted)
    let pruned = try await prune("all=1&filters=" + (try encoded(["type": ["regular"]])))
    #expect(pruned.status == 200)
    #expect(
        try JSON.decode(pruned.body) == ["CachesDeleted": ["first-record", "second-record"], "SpaceReclaimed": 5096])
    let command = try #require(await runtime.archiveRequests.last)["Cmd"].strings
    #expect(Array(command.dropFirst(3)) == ["prune", "--format", "{{json .}}", "--all", "--filter", "type==regular"])
    // Freed blocks are returned to macOS by trimming the builder's sparse disk.
    // Trims run in the background; the first starts right away.
    try await eventually { await runtime.executedCommands.contains(["/bin/sh", "-c", "sync && /sbin/fstrim /"]) }
    // A failed trim leaves the response alone.
    await runtime.buildCtlResult("prune", data: deleted)
    await runtime.probe(code: 1)
    let untrimmed = try await prune("all=1")
    let untrimmedBody = try JSON.decode(untrimmed.body)
    #expect(untrimmed.status == 200 && untrimmedBody["SpaceReclaimed"] == 5096)
    await runtime.probe(code: 0)

    let requests = await runtime.archiveRequests.count
    let rejected = try await prune("filters=" + (try encoded(["type": ["a", "b"]])))
    #expect(rejected.status == 400)
    #expect(await runtime.archiveRequests.count == requests)
    await runtime.buildCtlResult("prune", code: 1)
    #expect(try await prune("").status == 502)
    await runtime.buildCtlResult("du", code: 1)
    let failed = await gateway.handle(try Request(method: "GET", uri: "/v1.45/system/df?type=build-cache"))
    #expect(failed.status == 502)
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func buildCacheDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    await runtime.replaceSnapshot("buildkit", with: ["id": "buildkit", "status": ["state": "running"]])
    await runtime.buildCtlResult("du", data: try cacheRecords.data())
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    environment["DOCKER_HOST"] = "unix://" + server.socket
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    do {
        let summary = try await docker.run(["system", "df", "--format", "{{.Type}} {{.TotalCount}} {{.Active}}"])
        try #require(summary.code == 0, "\(String(decoding: summary.stderr, as: UTF8.self))")
        #expect(String(decoding: summary.stdout, as: UTF8.self).contains("Build Cache 2 1"))
        let verbose = try await docker.run(["system", "df", "-v"])
        try #require(verbose.code == 0, "\(String(decoding: verbose.stderr, as: UTF8.self))")
        let text = String(decoding: verbose.stdout, as: UTF8.self)
        #expect(text.contains("first-record") && text.contains("second-recor"))
        #expect(text.contains("source.local"))
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

@Test func buildCachePruneThatDeletesNothingDoesNotTrim() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    await runtime.replaceSnapshot("buildkit", with: ["id": "buildkit", "status": ["state": "running"]])
    await runtime.buildCtlResult("prune", data: Data())
    let response = await gateway.handle(try Request(method: "POST", uri: "/v1.45/build/prune"))
    #expect(try JSON.decode(response.body) == ["CachesDeleted": [], "SpaceReclaimed": 0])
    try await Task.sleep(for: .milliseconds(200))
    #expect(!(await runtime.executedCommands.contains { $0.last?.hasSuffix("fstrim /") == true }))
}

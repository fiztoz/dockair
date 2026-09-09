import Foundation

@testable import DockAirCore

actor FixtureRuntime: ContainerRuntime {
    var createCount = 0
    var records: [String: JSON] = [:]
    var listedImages: [JSON] = [fixtureImage]
    var pushed: [String] = []
    var lastRecord: ContainerRecord?
    func health() -> JSON { ["apiServerVersion": "1.3.1"] }
    func containers() -> [JSON] { Array(records.values) }
    func container(_ name: String) throws -> JSON {
        guard let value = records[name] else { throw missing("container", name) }
        return value
    }
    func create(_ record: ContainerRecord, network: String) async throws {
        createCount += 1
        lastRecord = record
        try await Task.sleep(for: .milliseconds(30))
        records[record.runtimeName] = [
            "id": .string(record.runtimeName), "status": ["state": "stopped"],
            "configuration": [
                "initProcess": ["executable": "sleep", "arguments": ["300"], "environment": []],
                "image": ["descriptor": ["digest": "sha256:fixture"]],
            ],
        ]
    }
    func start(_ name: String) -> any RuntimeProcess {
        if var record = records[name] {
            var status = record["status"]
            status["state"] = "running"
            status["startedDate"] = .string(nowString())
            record["status"] = status
            records[name] = record
        }
        return FixtureProcess()
    }
    func stop(_ name: String, seconds: Int32, signal: String?) {
        if var record = records[name] {
            var status = record["status"]
            status["state"] = "stopped"
            record["status"] = status
            records[name] = record
        }
    }
    func kill(_ name: String, signal: String) throws {
        guard records[name]?["status"]["state"].string == "running" else {
            throw conflict("container is not running")
        }
    }
    func delete(_ name: String, force: Bool) { records.removeValue(forKey: name) }
    func logs(_ name: String) throws -> FileHandle { throw unsupported("fixture logs") }
    func execute(_ name: String, request: JSON, output: @escaping @Sendable (UInt8, Data) async throws -> Void)
        async throws -> Int32
    { 0 }
    func images() -> [JSON] { listedImages }
    func addImage(_ image: JSON) { listedImages.append(image) }
    func image(_ reference: String) -> JSON {
        listedImages.first { $0["configuration"]["name"].string == reference } ?? listedImages[0]
    }
    private var holdPull = false
    private var pullContinuation: CheckedContinuation<Void, Never>?
    func holdImagePull() { holdPull = true }
    func releaseImagePull() {
        holdPull = false
        pullContinuation?.resume()
        pullContinuation = nil
    }
    func pull(
        _ reference: String, platform: String,
        progress: @escaping @Sendable (ImagePullProgress) async -> Void
    ) async {
        await progress(.init(bytes: 250, totalBytes: 1000, blobs: 1, totalBlobs: 3))
        if holdPull { await withCheckedContinuation { pullContinuation = $0 } }
        await progress(.init(bytes: 1000, totalBytes: 1000, blobs: 3, totalBlobs: 3))
    }
    func tag(_ reference: String, target: String) {}
    func push(_ reference: String) { pushed.append(reference) }
    func deleteImage(_ reference: String) {}
    func networks() -> [JSON] { [] }
    func createNetwork(name: String, internalOnly: Bool, subnet: String, labels: [String: String]) {}
    func deleteNetwork(_ name: String) {}
}
struct FixtureProcess: RuntimeProcess {
    func wait() async throws -> Int32 { 0 }
    func kill() async throws {}
}
let fixtureImage: JSON = [
    "configuration": [
        "name": "docker.io/library/alpine:3.22", "creationDate": "2026-09-08T00:00:00Z",
        "descriptor": ["digest": "sha256:fixture"],
    ],
    "variants": [
        [
            "platform": ["os": "linux", "architecture": "arm64"], "size": 1024,
            "config": [
                "config": [
                    "Cmd": ["sh"], "Env": ["PATH=/bin:/usr/bin"], "ExposedPorts": ["80/tcp": [:]],
                    "WorkingDir": "/home",
                ], "rootfs": ["type": "layers", "diff_ids": []],
            ],
        ]
    ],
]
let danglingFixtureImage: JSON = [
    "configuration": [
        "name": "sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd",
        "creationDate": "2026-09-08T00:00:00Z",
        "descriptor": ["digest": "sha256:danglingfixture"],
    ],
    "variants": [
        [
            "platform": ["os": "linux", "architecture": "arm64"], "size": 1,
            "config": ["config": [:], "rootfs": ["type": "layers", "diff_ids": []]],
        ]
    ],
]

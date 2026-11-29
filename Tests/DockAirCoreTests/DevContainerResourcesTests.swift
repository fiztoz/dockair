import Foundation
import Testing

@testable import DockAirCore

private func labels(_ metadata: String) -> JSON { ["devcontainer.metadata": .string(metadata)] }

@Test func devContainerHostRequirementsMergeLikeTheCLI() {
    #expect(devContainerHostRequirements([:]) == (nil, nil))
    #expect(devContainerHostRequirements(labels("not json")) == (nil, nil))
    #expect(devContainerHostRequirements(labels(#"{"hostRequirements":{"memory":"4gb","cpus":2}}"#)) == (4 << 30, 2))
    // Image, Feature and devcontainer.json entries: the largest stated minimum wins.
    let merged = labels(
        #"[{"hostRequirements":{"memory":"8gb"}},{"remoteUser":"vscode"},{"hostRequirements":{"memory":"512mb","cpus":6}}]"#
    )
    #expect(devContainerHostRequirements(merged) == (8 << 30, 6))
    for (memory, bytes) in [("2048", Int64(2048)), ("3kb", 3 << 10), ("1tb", 1 << 40), ("4GB", nil), ("1.5gb", nil)] {
        let parsed = devContainerHostRequirements(labels(#"[{"hostRequirements":{"memory":"\#(memory)"}}]"#))
        #expect(parsed.memory == bytes, "\(memory)")
    }
    #expect(devContainerHostRequirements(labels(#"[{"hostRequirements":{"cpus":0,"storage":"32gb"}}]"#)) == (nil, nil))
}

@Test func devContainerRequirementsSizeTheVMOnlyWithoutAnExplicitLimit() throws {
    let gib: Int64 = 1 << 30
    func size(_ metadata: String, host: JSON = [:], memory: UInt64 = 16 << 30, cpus: Int = 10) -> (
        RequirementSize?, String?
    ) {
        devContainerVMSize(["Labels": labels(metadata), "HostConfig": host], physicalMemory: memory, hostCPUs: cpus)
    }
    // Containers without Dev Container metadata keep Apple's default.
    #expect(devContainerVMSize(["HostConfig": [:]]) == (nil, nil))
    #expect(devContainerVMSize(["Labels": ["devcontainer.metadata": "not json"], "HostConfig": [:]]) == (nil, nil))
    // A Dev Container that states nothing gets the 4 GiB minimum.
    let (minimum, warning) = size(#"[{"remoteUser":"vscode"}]"#)
    #expect(minimum == RequirementSize(memory: 4 * gib, cpus: nil))
    #expect(
        warning
            == "DockAir sized this Dev Container's VM to 4 GiB and 4 CPUs: Dev Containers get at least 4 GiB,"
            + " more when hostRequirements ask. Without a limit Apple Container gives 1 GiB and 4 CPUs;"
            + " set --memory or --cpus to choose a size")
    #expect(size(#"{"hostRequirements":{"memory":"1gb","cpus":4}}"#).0 == RequirementSize(memory: 4 * gib, cpus: nil))
    // Larger requirements grow it further.
    #expect(size(#"[{"hostRequirements":{"memory":"6gb","cpus":2}}]"#).0 == RequirementSize(memory: 6 * gib, cpus: nil))
    // An explicit limit wins for that resource only.
    let (cpusOnly, _) = size(#"{"hostRequirements":{"memory":"8gb","cpus":8}}"#, host: ["Memory": .integer(2 * gib)])
    #expect(cpusOnly == RequirementSize(memory: nil, cpus: 8))
    let (none, quiet) = size(
        #"{"hostRequirements":{"memory":"8gb","cpus":8}}"#,
        host: ["Memory": .integer(2 * gib), "NanoCpus": 2_000_000_000])
    #expect(none == nil && quiet == nil)
    // The Mac bounds the VM.
    let (capped, cappedWarning) = size(#"{"hostRequirements":{"memory":"64gb","cpus":32}}"#, memory: 16 << 30, cpus: 10)
    #expect(capped == RequirementSize(memory: 16 * gib, cpus: 10))
    #expect(cappedWarning?.contains("16 GiB and 10 CPUs, capped at this Mac's capacity") == true)
    #expect(formatVMMemory(3 << 29) == "1536 MiB")
    // config.toml's [container] defaults: nothing here shrinks them, and requirements grow from them.
    let roomy = VMSize(memory: 8 * gib, cpus: 8)
    #expect(
        devContainerVMSize(
            ["Labels": labels(#"{"hostRequirements":{"memory":"4gb","cpus":6}}"#), "HostConfig": [:]], defaults: roomy)
            == (nil, nil))
    let (fromTwo, twoWarning) = devContainerVMSize(
        ["Labels": labels(#"{"hostRequirements":{"cpus":4}}"#), "HostConfig": [:]],
        defaults: VMSize(memory: 2 * gib, cpus: 2), hostCPUs: 10)
    #expect(fromTwo == RequirementSize(memory: 4 * gib, cpus: 4))
    #expect(twoWarning?.contains("Without a limit Apple Container gives 2 GiB and 2 CPUs") == true)
}

/// The size is part of the container record, so it must survive a gateway restart.
@Test func requirementSizeSurvivesTheStateFile() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    var record = ContainerRecord(
        id: "abc", name: "dev", runtimeName: "dev", created: "", config: [:], platform: "linux/arm64", mounts: [])
    record.requirementSize = RequirementSize(memory: 3 << 30, cpus: nil)
    let store = try Store(directory: directory)
    try store.update { $0.containers["abc"] = record }
    let saved = try JSONDecoder().decode(
        Snapshot.self, from: Data(contentsOf: URL(fileURLWithPath: directory + "/state.json")))
    #expect(saved.containers["abc"]?.requirementSize == record.requirementSize)
}

/// The Dev Containers CLI labels an image-based container with its merged metadata.
@Test(.enabled(if: (try? executablePath("docker")) != nil))
func devContainerRequirementsReachTheDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: FixtureRuntime()), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    do {
        let metadata = #"[{"remoteUser":"vscode"},{"hostRequirements":{"memory":"3gb"}}]"#
        let created = try await docker.run([
            "create", "--label", "devcontainer.metadata=" + metadata, "alpine:3.22", "true",
        ])
        let stderr = String(decoding: created.stderr, as: UTF8.self)
        #expect(created.code == 0, "\(stderr)")
        #expect(
            stderr.contains("WARNING: DockAir sized this Dev Container's VM to 4 GiB and 4 CPUs"))
        let id = String(decoding: created.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(store.snapshot().containers[id]?.requirementSize == RequirementSize(memory: 4 << 30, cpus: nil))
        // Docker inspect still reports the request, which set no limit.
        let inspected = try JSON.decode(try await docker.checked(["inspect", id])).array.first
        #expect(inspected?["HostConfig"]["Memory"] == .integer(0))
        let explicit = try await docker.run([
            "create", "--memory", "2g", "--label", "devcontainer.metadata=" + metadata, "alpine:3.22", "true",
        ])
        #expect(explicit.code == 0 && !String(decoding: explicit.stderr, as: UTF8.self).contains("WARNING"))
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

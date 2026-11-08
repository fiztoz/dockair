import Foundation
import Testing

@testable import DockAirCore

@Test func appleResourceLimitsFailBeforeCreationSideEffects() async throws {
    let mib: Int64 = 1 << 20
    let cores = Int64(ProcessInfo.processInfo.processorCount)
    try validateNativeResources(memory: 0, nanoCPUs: 0)
    try validateNativeResources(memory: 200 * mib, nanoCPUs: cores * 1_000_000_000)
    for (memory, cpus, message) in [
        (200 * mib - 1, Int64(0), "minimum memory amount allowed is 200 MiB"),
        (128 * mib, 0, "minimum memory amount allowed is 200 MiB"),
        (0, cores + 1, "cpus must be between 1 and \(cores)"),
    ] {
        let error = #expect(throws: APIError.self) {
            try validateNativeResources(memory: memory, nanoCPUs: cpus * 1_000_000_000)
        }
        #expect(error?.status == 400 && error?.message.contains(message) == true, "\(memory) \(cpus)")
    }
    try await withContainerSizeFixture { f in
        let creates = await f.runtime.createCount
        func create(_ name: String, _ host: JSON) async throws -> Int {
            await f.gateway.handle(
                try Request(
                    method: "POST", uri: "/containers/create?name=" + name,
                    body: JSON.object(["Image": "alpine:3.22", "HostConfig": host, "Volumes": ["/data": [:]]]).data())
            ).status
        }
        let small = try await create("small", ["NetworkMode": "none", "Memory": .integer(128 * mib)])
        let wide = try await create("wide", ["NetworkMode": "none", "NanoCpus": .integer((cores + 1) * 1_000_000_000)])
        #expect(small == 400 && wide == 400)
        #expect(await f.runtime.createCount == creates)
        #expect(f.store.snapshot().containers.isEmpty && f.store.snapshot().volumes.isEmpty)
        let minimum = try await create("minimum", ["NetworkMode": "none", "Memory": .integer(200 * mib)])
        #expect(minimum == 201)
        #expect(await f.runtime.createCount == creates + 1)
    }
}

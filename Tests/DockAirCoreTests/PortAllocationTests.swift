import Darwin
import Foundation
import Testing

@testable import DockAirCore

private func portConfig(_ bindings: JSON, publishAll: Bool = false) -> JSON {
    ["Image": "alpine:3.22", "HostConfig": ["PortBindings": bindings, "PublishAllPorts": .bool(publishAll)]]
}

@Test func automaticPortValidationAndPublishAll() throws {
    for value in [JSON.null, "", "0", "49152"] {
        let config = portConfig(["8080/tcp": [["HostPort": value]], "8081/udp": [["HostIp": "127.0.0.1"]]])
        try validateCreate(config)
        #expect(try requestedPortBindings(config).count == 2)
    }
    for bindings: JSON in [
        ["8080/tcp": [false]], ["8080/tcp": [nil]], ["8080/tcp": "bad"],
        ["8080/tcp": [["HostPort": 0]]], ["8080/tcp": [["HostPort": "-1"]]],
        ["8080/tcp": [["HostPort": "65536"]]], ["8080/tcp": [["HostPort": "1-10"]]],
        ["8080/tcp": [["HostPort": "+80"]]], ["8080/tcp": [["HostPort": " 80"]]],
        ["8080/tcp": [["HostIp": "::1"]]], ["8080/tcp": [["HostIp": "127.0.0.1\0evil"]]],
        ["0/tcp": [[:]]], ["80/sctp": [[:]]], ["80/tcp/": [[:]]],
        ["80/tcp": [["HostPort": "50000"]], "81/tcp": [["HostPort": "50000", "HostIp": "127.0.0.1"]]],
    ] {
        #expect(throws: (any Error).self) { try validateCreate(portConfig(bindings)) }
    }
    var config = portConfig(["80/tcp": [["HostPort": "50000"]]], publishAll: true)
    config["ExposedPorts"] = ["81/udp": [:]]
    mergeImageConfig(&config, image: ["ExposedPorts": ["80/tcp": [:], "82/tcp": [:]]])
    let bindings = try requestedPortBindings(config)
    #expect(bindings.count == 3)
    #expect(bindings.filter { $0.hostPort == 0 }.map(\.key) == ["81/udp", "82/tcp"])
    config["ExposedPorts"] = .object(Dictionary(uniqueKeysWithValues: (1...65).map { ("\($0)/tcp", JSON.object([:])) }))
    #expect(throws: (any Error).self) { _ = try requestedPortBindings(config) }
    #expect(try requestedPortBindings(["ExposedPorts": ["80/tcp": [:]]]).isEmpty)
}

@Test func automaticPortsSkipBusyAndReservedPortsAndReleaseProbes() async throws {
    for proto in ["tcp", "udp"] {
        let busy = try availablePort()
        let occupied = PortReservations()
        #expect(try occupied.bindPort(busy, ip: "0.0.0.0", proto: proto))
        defer { occupied.release() }
        let reserved = try availablePort()
        let free = try availablePort()
        var config = portConfig(["8080/\(proto)": [["HostIp": "127.0.0.1"]]])
        let probes = try allocatePublishedPorts(
            &config, bindings: requestedPortBindings(config), excluding: ["\(reserved)/\(proto)"],
            candidates: [busy, reserved, free])
        #expect(config["HostConfig"]["PortBindings"]["8080/\(proto)"].array.first?["HostPort"].string == String(free))
        let competitor = PortReservations()
        #expect(try !competitor.bindPort(free, ip: "0.0.0.0", proto: proto))
        probes.release()
        // Parallel ProcessRunner tests can briefly inherit a socket between
        // fork and exec; CLOEXEC releases that copy when exec completes.
        try await eventually { try competitor.bindPort(free, ip: "0.0.0.0", proto: proto) }
        competitor.release()
    }
}

@Test func automaticPortExhaustionRollsBackAllProbesAndConfiguration() throws {
    let free = try availablePort()
    var config = portConfig(["80/tcp": [[:]], "81/tcp": [[:]]])
    let original = config
    #expect(throws: (any Error).self) {
        _ = try allocatePublishedPorts(
            &config, bindings: requestedPortBindings(config), excluding: [], candidates: [free])
    }
    #expect(config == original)
    let probe = PortReservations()
    #expect(try probe.bindPort(free, ip: "0.0.0.0", proto: "tcp"))
    probe.release()
    // Fixed mappings in the same request are excluded before any allocation,
    // even when they follow the automatic mapping in sorted order.
    config = portConfig(["80/tcp": [[:]], "81/tcp": [["HostPort": .string(String(free))]]])
    #expect(throws: (any Error).self) {
        _ = try allocatePublishedPorts(
            &config, bindings: requestedPortBindings(config), excluding: [], candidates: [free])
    }
}

@Test func automaticPortsReserveStoredAndNativeStoppedMappings() throws {
    var snapshot = Snapshot()
    snapshot.containers["stored"] = ContainerRecord(
        id: "stored", name: "stored", runtimeName: "stored", created: nowString(),
        config: portConfig(["80/tcp": [["HostPort": "50000"]]]), platform: "", mounts: [])
    let native: JSON = [
        "status": ["state": "stopped"],
        "configuration": ["publishedPorts": [["hostPort": 50001, "count": 2, "proto": "udp"]]],
    ]
    #expect(reservedHostPorts(snapshot: snapshot, native: [native]) == ["50000/tcp", "50001/udp", "50002/udp"])
}

@Test func automaticPortsPersistAndConcurrentCreatesRemainDistinct() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    do {
        let store = try Store(directory: directory)
        let gateway = Gateway(store: store, runtime: runtime)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<8 {
                group.addTask {
                    let config = portConfig(["8080/tcp": [[:]], "8081/udp": [["HostPort": "0"]]])
                    let response = await gateway.handle(
                        try Request(method: "POST", uri: "/containers/create?name=ports-\(index)", body: config.data()))
                    #expect(response.status == 201, "\(String(decoding: response.body, as: UTF8.self))")
                }
            }
            try await group.waitForAll()
        }
        let records = store.snapshot().containers.values
        #expect(records.count == 8)
        #expect(reservedHostPorts(snapshot: store.snapshot(), native: []).count == 16)
        for record in records {
            let response = await gateway.handle(try Request(method: "GET", uri: "/containers/\(record.id)/json"))
            let inspected = try JSON.decode(response.body)
            for (key, value) in record.config["HostConfig"]["PortBindings"].object {
                #expect(inspected["NetworkSettings"]["Ports"][key] == value)
            }
            #expect(inspected["NetworkSettings"]["Ports"]["80/tcp"] == .null)
            #expect(try publishedPorts(record.config["HostConfig"]).count == 2)
        }
        await gateway.closeStreams()
    }
    let reopened = try Store(directory: directory)
    let gateway = Gateway(store: reopened, runtime: runtime)
    let record = try reopened.container("ports-0")
    let before = record.config["HostConfig"]["PortBindings"]
    await runtime.setStartFailure(true)
    #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/ports-0/start")).status == 502)
    #expect(try reopened.container("ports-0").config["HostConfig"]["PortBindings"] == before)
    #expect(await gateway.handle(try Request(method: "DELETE", uri: "/containers/ports-0")).status == 204)
    #expect(reservedHostPorts(snapshot: reopened.snapshot(), native: []).count == 14)
    await gateway.closeStreams()
}

@Test func automaticPortProbesSurviveNativeCreateAndReleaseOnFailure() async throws {
    for mode in ["success", "native-failure", "cancelled", "save-failure"] {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let runtime = FixtureRuntime()
        await runtime.pauseCreate(failing: mode == "native-failure")
        let store = try Store(directory: directory)
        let gateway = Gateway(store: store, runtime: runtime)
        let task = Task {
            await gateway.handle(
                try Request(
                    method: "POST", uri: "/containers/create?name=probe-held",
                    body: portConfig(["80/tcp": [[:]]]).data()))
        }
        for _ in 0..<200 where !(await runtime.createPending) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await runtime.createPending)
        let record = try #require(await runtime.lastRecord)
        let port = try #require(
            UInt16(record.config["HostConfig"]["PortBindings"]["80/tcp"].array[0]["HostPort"].string))
        let probe = PortReservations()
        #expect(try !probe.bindPort(port, ip: "0.0.0.0", proto: "tcp"))
        if mode == "cancelled" { task.cancel() }
        if mode == "save-failure" {
            try FileManager.default.createDirectory(
                atPath: directory + "/state.json", withIntermediateDirectories: false)
        }
        await runtime.releaseCreate()
        let result = try await task.value
        #expect((result.status == 201) == (mode == "success"))
        #expect(store.snapshot().containers.count == (mode == "success" ? 1 : 0))
        #expect(try await runtime.containers().count == (mode == "success" ? 1 : 0))
        // Parallel ProcessRunner tests can briefly inherit a socket between
        // fork and exec; CLOEXEC releases that copy when exec completes.
        var released = false
        for _ in 0..<100 {
            if try probe.bindPort(port, ip: "0.0.0.0", proto: "tcp") {
                released = true
                break
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(released, "reservation survived \(mode)")
        probe.release()
        await gateway.closeStreams()
    }
}

@Test func automaticPortsRejectUnsupportedRequestsBeforeCreatingResources() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory)
    let gateway = Gateway(store: store, runtime: runtime)
    for host: JSON in [
        ["PortBindings": ["80/tcp": [[:]]], "NetworkMode": "none"],
        ["PortBindings": ["80/tcp": [["HostIp": "::1"]]]],
        ["PortBindings": ["80/tcp": [["HostPort": "50000-50010"]]]],
    ] {
        var config: JSON = ["Image": "alpine:3.22", "HostConfig": host, "Volumes": ["/data": [:]]]
        config["HostConfig"]["Binds"] = ["new-volume:/other"]
        let result = await gateway.handle(try Request(method: "POST", uri: "/containers/create", body: config.data()))
        #expect(result.status == 501)
    }
    #expect(await runtime.createCount == 0)
    #expect(store.snapshot().containers.isEmpty && store.snapshot().volumes.isEmpty)
    await gateway.closeStreams()
}

/// Apple reports a taken published port without naming it; DockAir names the port after the failure.
@Test func publishedPortConflictNamesTheHostPortAnotherProcessHolds() async throws {
    let busy = try availablePort()
    let holder = PortReservations()
    defer { holder.release() }
    #expect(try holder.bindPort(busy, ip: "0.0.0.0", proto: "tcp"))
    let free = try availablePort()
    let config = portConfig([
        "80/tcp": [["HostPort": .string(String(busy))]], "81/tcp": [["HostPort": .string(String(free))]],
    ])
    let failure = APIError(
        500,
        #"failed to bootstrap container log (cause: "bind(descriptor:ptr:bytes:): Address already in use) (errno: 48)")"#
    )
    let named = try #require(publishedPortConflict(failure, config: config))
    #expect(
        named.status == 500 && named.message == "failed to bind host port 0.0.0.0:\(busy)/tcp: address already in use")
    #expect(publishedPortConflict(APIError(500, "failed to bootstrap container"), config: config) == nil)
    holder.release()
    try await eventually { publishedPortConflict(failure, config: config) == nil }
}

import DockAirCore
import Foundation
import Testing

@testable import DockAirDesktop

private let machineID = String(repeating: "a", count: 64)
private let sample = Data(#"{"CPUPerc":"152.7%","MemUsage":"1.5GiB / 3GiB"}"#.utf8)
private func row(_ id: String = machineID, _ state: String = "running") -> Data {
    Data(
        """
        {"ID":"\(id)","Names":"web","Image":"local:dev","State":"\(state)","Status":"Up"}
        """.utf8)
}

@Test func desktopIgnoresDockerContextsAndRemoteHosts() throws {
    let cli = DesktopClient(environment: [
        "DOCKAIR_HOME": "/tmp/my private store", "DOCKER_HOST": "tcp://invalid",
        "DOCKER_CONTEXT": "remote", "DOCKER_CONFIG": "/unused",
    ])
    #expect(cli.environment.isEmpty)
    #expect(try cli.arguments(["ps"]) == ["--host", "unix:///tmp/my private store/docker.sock", "ps"])
    #expect(throws: (any Error).self) { try DesktopClient(environment: ["DOCKAIR_HOME": "relative"]).arguments([]) }
    #expect(throws: (any Error).self) { try Machine.list(row("-a")) }
    #expect(throws: (any Error).self) { try Machine.list(row() + Data([10]) + row()) }
}

@Test func desktopOrchardLinkUsesUniqueNativeIdentity() throws {
    let machine = try #require(try Machine.list(row()).first)
    func native(_ name: String, _ owner: String) -> JSON {
        ["configuration": ["id": .string(name), "labels": ["io.dockair.id": .string(owner)]]]
    }
    let owned = native("before-rename", machineID)
    let unrelated = native(machine.name, "other")
    #expect(try machine.orchardLink(in: [unrelated, owned]).absoluteString == "orchard://container/before-rename")
    #expect(throws: APIError.self) { try machine.orchardLink(in: [unrelated]) }
    #expect(throws: APIError.self) { try machine.orchardLink(in: [owned, native("copy", machineID)]) }
    #expect(throws: APIError.self) { try machine.orchardLink(in: [native("x/../y", machineID)]) }
}

@Test func desktopStatsPreserveMulticoreCPUAndConvertMemory() throws {
    let current = try Sample(sample)
    #expect(current.cpu == 152.7)
    #expect(current.memory == 1536)
    #expect(throws: (any Error).self) { try Sample(Data(#"{"CPUPerc":"NaN%","MemUsage":"--"}"#.utf8)) }
}

private actor Engine {
    var state = "running"
    var mutations: [[String]] = []
    func replaceState() { state = "paused" }
    func run(_ args: [String]) throws -> Data {
        switch args.first {
        case "ps": return row(machineID, state)
        case "logs":
            #expect(args == ["logs", "--tail", "200", machineID])
            return Data("example".utf8)
        case "stats": return sample
        case "start", "stop":
            mutations.append(args)
            state = args[0] == "stop" ? "exited" : "running"
            return Data()
        default: throw CocoaError(.featureUnsupported)
        }
    }
}

@MainActor @Test func desktopControlsUseFullIDAndRejectStaleConfirmation() async throws {
    let engine = Engine()
    let fleet = Fleet { try await engine.run($0) }
    await fleet.refresh()
    #expect(fleet.logs == "example")
    #expect(fleet.samples.first?.cpu == 152.7)
    let running = try #require(fleet.current)
    await fleet.change(running)
    let stopped = try #require(fleet.current)
    #expect(!stopped.running)
    await fleet.change(stopped)
    await engine.replaceState()
    await fleet.change(running)
    #expect(fleet.problem != nil)
    #expect(await engine.mutations == [["stop", machineID], ["start", machineID]])
    fleet.selected = nil
    #expect(fleet.logs.isEmpty && fleet.samples.isEmpty)
}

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
    var requests: [String] = []
    private var id = machineID
    func replaceContainer() { id = String(repeating: "b", count: 64) }
    func replaceState() { state = "paused" }
    func run(_ args: [String]) throws -> Data {
        requests.append(args.first ?? "")
        switch args.first {
        case "ps": return row(id, state)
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

@MainActor @Test func desktopOverviewDiscardsSupersededPoll() async {
    actor Inventory {
        let started = AsyncStream<Void>.makeStream()
        private var pending: CheckedContinuation<Data, Never>?
        func poll() async -> Data {
            if pending != nil { return Data() }
            return await withCheckedContinuation { reply in
                pending = reply
                started.continuation.finish()
            }
        }
        func complete() { pending?.resume(returning: row()) }
    }
    let inventory = Inventory()
    let fleet = Fleet { _ in await inventory.poll() }
    let old = Task { await fleet.refresh() }
    for await _ in inventory.started.stream {}
    await fleet.refresh()
    await inventory.complete()
    await old.value
    #expect(fleet.summary?.total == 0)
}

@MainActor @Test func desktopOverviewDistinguishesUnavailableFromEmpty() async {
    let unavailable = Fleet { _ in throw CocoaError(.fileReadUnknown) }
    await unavailable.refresh()
    #expect(unavailable.summary == nil && unavailable.problem != nil)
    let empty = Fleet { _ in Data() }
    #expect(empty.summary == nil && empty.problem == nil)
    await empty.refresh()
    #expect(empty.summary?.total == 0 && empty.problem == nil)
}

@MainActor @Test func desktopSidebarSeparatesOutagesFromEmptyInventoryAndRecovers() async {
    actor Inventory {
        var attempt = 0
        func list() throws -> Data {
            attempt += 1
            switch attempt {
            case 2: throw CocoaError(.fileReadUnknown)
            case 3: return Data()
            default: return row()
            }
        }
    }
    let inventory = Inventory()
    let fleet = Fleet { _ in try await inventory.list() }
    #expect(fleet.sidebarStatus == "Checking containers…")
    await fleet.refresh()
    #expect(fleet.sidebarStatus == nil && fleet.machines.count == 1)
    await fleet.refresh()
    #expect(fleet.sidebarStatus == "Inventory unavailable" && fleet.machines.isEmpty)
    await fleet.refresh()
    #expect(fleet.sidebarStatus == "No containers" && fleet.problem == nil)
    await fleet.refresh()
    #expect(fleet.sidebarStatus == nil && fleet.machines.count == 1)
}

@MainActor @Test func desktopConsoleStopsOnSelectionChangeAndSuppressesLogPolling() async throws {
    let engine = Engine()
    let fleet = Fleet { try await engine.run($0) }
    fleet.selected = machineID
    await fleet.refresh()
    let target = try #require(fleet.current)
    defer { fleet.console.reset() }
    fleet.open(.logs, for: target) { _, _, output in
        try await output(Data("stream".utf8))
        try await Task.sleep(for: .seconds(10))
        return 0
    }
    try await waitForConsole(fleet.console) { fleet.console.text == "stream" }
    await fleet.refresh()
    #expect(await engine.requests == ["ps", "logs", "stats", "ps", "ps", "stats"])
    await engine.replaceContainer()
    await fleet.refresh()
    #expect(fleet.selected == nil && !fleet.console.active)
    #expect(fleet.console.text.isEmpty && fleet.console.mode == nil)
}

@MainActor @Test func desktopOverviewNeverFollowsReplacementOrFetchesUnselectedLogs() async throws {
    let engine = Engine()
    let fleet = Fleet { try await engine.run($0) }
    await fleet.refresh()
    #expect(fleet.current == nil)
    #expect(await engine.requests == ["ps"])
    fleet.selected = machineID
    await fleet.refresh()
    #expect(fleet.logs == "example")
    await engine.replaceContainer()
    await fleet.refresh()
    #expect(fleet.selected == nil)
    #expect(fleet.logs.isEmpty && fleet.samples.isEmpty)
    #expect(await engine.requests == ["ps", "ps", "logs", "stats", "ps"])
}

@MainActor @Test func desktopLeavingAndReturningInvalidatesPendingConfirmation() async throws {
    actor DelayedCheck {
        let started = AsyncStream<Void>.makeStream()
        var pending: CheckedContinuation<Void, Never>?
        var calls = 0
        var mutations = 0
        func run(_ args: [String]) async -> Data {
            guard args.first == "ps" else {
                if args.first == "stop" { mutations += 1 }
                return Data()
            }
            calls += 1
            if calls == 2 {
                await withCheckedContinuation { reply in
                    pending = reply
                    started.continuation.finish()
                }
            }
            return row()
        }
        func resume() { pending?.resume() }
    }
    let check = DelayedCheck()
    let fleet = Fleet { await check.run($0) }
    await fleet.refresh()
    fleet.selected = machineID
    let target = try #require(fleet.current)
    let action = Task { await fleet.change(target) }
    for await _ in check.started.stream {}
    fleet.selected = nil
    fleet.selected = machineID
    await check.resume()
    await action.value
    #expect(await check.mutations == 0)
    #expect(fleet.problem == nil && fleet.actionError != nil)
}

@MainActor @Test func desktopControlsUseFullIDAndRejectStaleConfirmation() async throws {
    let engine = Engine()
    let fleet = Fleet { try await engine.run($0) }
    await fleet.refresh()
    fleet.selected = machineID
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

import Foundation
import Testing

import struct DockAirCore.APIError

@testable import DockAirDesktop

private func replica(_ digit: String, state: String = "running", service: String = "web") -> String {
    let id = String(repeating: digit, count: 64)
    let hash = String(repeating: "b", count: 64)
    return
        #"{"ID":"\#(id)","Names":"app-\#(service)-\#(digit)","State":"\#(state)","Service":"\#(service)","Project":"app","Number":"\#(digit)","OneOff":"False","Hash":"\#(hash)","Directory":"/missing","Files":"/missing/app.yaml"}"#
}

private actor ComposeScript {
    var replies: [String]
    private(set) var mutations: [[String]] = []
    init(_ replies: [String]) { self.replies = replies }
    func run(_ args: [String]) throws -> Data {
        if args != ComposeProject.arguments { mutations.append(args) }
        guard !replies.isEmpty else { throw APIError(502, "Lost reply") }
        return Data(replies.removeFirst().utf8)
    }
}

@MainActor @Test func desktopComposeStopsAfterSelectionChangesBetweenTargets() async throws {
    actor Batch {
        let started = AsyncStream<Void>.makeStream()
        var pending: CheckedContinuation<Void, Never>?
        var mutations: [[String]] = []
        var inventoryRequests = 0
        func run(_ args: [String]) async -> Data {
            if args == ComposeProject.arguments {
                let state = mutations.isEmpty ? "running" : "exited"
                return Data((replica("1", state: state) + "\n" + replica("2")).utf8)
            }
            if args.first == "ps" {
                inventoryRequests += 1
            } else {
                mutations.append(args)
                if mutations.count == 1 {
                    await withCheckedContinuation { reply in
                        pending = reply
                        started.continuation.finish()
                    }
                }
            }
            return Data()
        }
        func resume() { pending?.resume() }
    }
    let batch = Batch()
    let fleet = Fleet { await batch.run($0) }
    let projects = try await fleet.projects()
    let plan = try #require(ComposeProject.Plan(projects[0], action: .stop))
    let action = Task { try await fleet.apply(plan) }
    for await _ in batch.started.stream {}
    await fleet.refresh()
    #expect(await batch.inventoryRequests == 0)
    fleet.selected = plan.targets[0].id
    fleet.selected = nil
    await batch.resume()
    await #expect(throws: APIError.self) { try await action.value }
    #expect(await batch.mutations == [["stop", plan.targets[0].id]])
    #expect(!fleet.busy)
}

@MainActor @Test func desktopComposeStopsOnReplacementOrLostReply() async throws {
    let pair = replica("1") + "\n" + replica("2")
    let changed = replica("1", state: "exited") + "\n" + replica("3")
    for replies in [[pair, pair, "", changed], [pair, pair]] {
        let script = ComposeScript(replies)
        let fleet = Fleet { try await script.run($0) }
        let projects = try await fleet.projects()
        let stop = try #require(ComposeProject.Plan(projects[0], action: .stop))
        await #expect(throws: APIError.self) { try await fleet.apply(stop) }
        #expect(await script.mutations == [["stop", String(repeating: "1", count: 64)]])
        #expect(!fleet.busy)
    }
}

@MainActor @Test func desktopComposeScopesServiceAndRemovesOnlyExitedMembers() async throws {
    let one = replica("1", state: "exited")
    let two = replica("2", state: "exited")
    let other = replica("3", service: "worker")
    let all = [one, two, other].joined(separator: "\n")
    let script = ComposeScript([all, all, "", two + "\n" + other, ""])
    let fleet = Fleet { try await script.run($0) }
    let projects = try await fleet.projects()
    #expect(ComposeProject.Plan(projects[0], action: .remove) == nil)
    let plan = try #require(ComposeProject.Plan(projects[0], action: .remove, service: "web"))
    try await fleet.apply(plan)
    #expect(await script.mutations == plan.targets.map { ["rm", $0.id] })
    #expect(plan.targets.count == 2)
}

@Test func desktopComposeRejectsConfigurationDriftAndAmbiguousOrigins() throws {
    let row = replica("1")
    let other = replica("2").replacingOccurrences(of: "/missing", with: "/different")
    let mixed = try ComposeProject.parse(Data((row + "\n" + other).utf8))
    #expect(!mixed[0].manageable)
    #expect(mixed[0].readOnlyReason == "Project paths differ between containers")
    let project = try ComposeProject.parse(Data(row.utf8))[0]
    let restart = try #require(ComposeProject.Plan(project, action: .restart))
    let changed = row.replacingOccurrences(of: "app.yaml", with: "new.yaml")
    #expect(throws: APIError.self) { try restart.verify(ComposeProject.parse(Data(changed.utf8)), completed: []) }
    let missing = try ComposeProject.parse(Data(row.replacingOccurrences(of: "/missing/app.yaml", with: "").utf8))
    #expect(!missing[0].manageable)
    #expect(missing[0].readOnlyReason == "Missing or invalid project paths")
}

@Test func desktopComposeExplainsBlockedActionsWithoutExposingLabels() throws {
    let hash = String(repeating: "b", count: 64)
    let first = replica("1")
    let second = replica("2")
    let cases = [
        (second.replacingOccurrences(of: hash, with: "web-v1"), "Missing or invalid configuration hash"),
        (
            second.replacingOccurrences(of: hash, with: String(repeating: "c", count: 64)),
            "Configuration hashes differ within a service"
        ),
        (
            second.replacingOccurrences(of: #""Number":"2""#, with: #""Number":"1""#),
            "Duplicate replica number within a service"
        ),
    ]
    for (other, reason) in cases {
        let project = try ComposeProject.parse(Data((first + "\n" + other).utf8))[0]
        #expect(project.readOnlyReason == reason)
        #expect(!project.manageable)
        #expect(ComposeProject.Plan(project, action: .restart) == nil)
        #expect(ComposeProject.Plan(project, action: .stop, service: "web") == nil)
    }
}

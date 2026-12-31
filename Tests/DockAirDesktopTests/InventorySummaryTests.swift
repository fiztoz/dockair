import Foundation
import Testing

@testable import DockAirDesktop

private func summaryMachine(
    _ id: String, name: String, image: String = "local:dev", state: String
) -> Machine {
    Machine(id: id, name: name, image: image, state: state, status: state)
}

@Test func desktopInventorySummaryCountsMixedStates() {
    let machines = [
        summaryMachine("a", name: "web", state: "running"),
        summaryMachine("b", name: "new", state: "created"),
        summaryMachine("c", name: "old", state: "exited"),
        summaryMachine("d", name: "paused", state: "paused"),
        summaryMachine("e", name: "dead", state: "dead"),
        summaryMachine("f", name: "restarting", state: "restarting"),
        summaryMachine("g", name: "unknown", state: "unknown"),
    ]

    let summary = InventorySummary(machines)
    #expect(summary.total == 7)
    #expect(summary.running == 1)
    #expect(summary.stopped == 2)
    #expect(summary.other == 4)
    #expect(summary == InventorySummary(machines))
    #expect(InventorySummary([]) == InventorySummary([]))
}

@Test func desktopInventorySummarySearchMatchesTrimmedSubstringAndPreservesOrder() {
    let machines = [
        summaryMachine("aaa111", name: "Web Frontend", image: "nginx:alpine", state: "running"),
        summaryMachine("bbb222", name: "database", image: "postgres:16", state: "running"),
        summaryMachine("ccc333", name: "worker", image: "local/Builder:dev", state: "exited"),
        summaryMachine("ddd444", name: "web api", image: "local/web", state: "paused"),
    ]

    #expect(InventorySummary.matching(machines, query: "") == machines)
    #expect(InventorySummary.matching(machines, query: "  \n ") == machines)
    #expect(InventorySummary.matching(machines, query: "  weB  ").map(\.id) == ["aaa111", "ddd444"])
    #expect(InventorySummary.matching(machines, query: "POSTGRES").map(\.id) == ["bbb222"])
    #expect(InventorySummary.matching(machines, query: "Builder").map(\.id) == ["ccc333"])
    #expect(InventorySummary.matching(machines, query: "DDD4").map(\.id) == ["ddd444"])
    #expect(InventorySummary.matching(machines, query: "missing").isEmpty)
}

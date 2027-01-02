import Darwin
import DockAirCore
import Foundation
import Testing

@testable import DockAirDesktop

private let target = Machine(
    id: String(repeating: "a", count: 64), name: "lab", image: "test", state: "running", status: "Up")

@MainActor
func waitForConsole(_ console: Console, until ready: () -> Bool) async throws {
    let end = ContinuousClock.now + .seconds(10)
    while !ready() {
        guard .now < end else { throw APIError(500, "Console state timeout: \(console.status)") }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor @Test func desktopConsoleRefusesStaleTargetAndIgnoresLateOutput() async throws {
    let console = Console()
    let replacement = Machine(
        id: String(repeating: "b", count: 64), name: target.name, image: target.image, state: "running", status: "Up")
    console.start(
        .shell, machine: target, inventory: { [replacement] },
        stream: { _, _, _ in
            Issue.record("Opened a shell on a replacement")
            return 1
        })
    try await waitForConsole(console) { !console.active }
    #expect(console.status.contains("changed"))
    let (started, signal) = AsyncStream<Console.Output>.makeStream()
    let (cancelled, done) = AsyncStream<Void>.makeStream()
    console.start(
        .logs, machine: target, inventory: { [target] },
        stream: { args, handle, output in
            #expect(args == ["logs", "--follow", "--tail", "200", target.id])
            #expect(handle == nil)
            try await output(Data("old".utf8))
            signal.yield(output)
            defer { done.finish() }
            try await Task.sleep(for: .seconds(10))
            return 1
        })
    var iterator = started.makeAsyncIterator()
    let reply = await iterator.next()
    let callback = try #require(reply)
    console.reset()
    for await _ in cancelled {}
    console.start(
        .logs, machine: replacement, inventory: { [replacement] },
        stream: { _, _, output in
            try await output(Data("new".utf8))
            return 0
        })
    await #expect(throws: CancellationError.self) { try await callback(Data("late".utf8)) }
    try await waitForConsole(console) { !console.active }
    #expect(console.text == "new" && console.status == "Exited 0")
}

@MainActor @Test func desktopShellUsesTTYAndBoundsInput() async throws {
    let console = Console()
    defer { console.reset() }
    let (sent, trigger) = AsyncStream<Void>.makeStream()
    console.start(
        .shell, machine: target, inventory: { [target] },
        stream: { args, input, output in
            #expect(args == ["exec", "-it", target.id, "/bin/sh"])
            let fd = try #require(input?.fileDescriptor)
            #expect(isatty(fd) == 1)
            for await _ in sent {}
            var bytes = [UInt8](repeating: 0, count: 16)
            try #require(fcntl(fd, F_SETFL, O_NONBLOCK) == 0)
            var received: [UInt8] = []
            while received.count < 10 {
                let count = Darwin.read(fd, &bytes, bytes.count)
                if count <= 0 { break }
                received.append(contentsOf: bytes.prefix(count))
            }
            #expect(received == Array("echo ok\r".utf8) + [3, 4])
            try await output(Data("ok\n".utf8))
            return 17
        })
    try await waitForConsole(console) { console.interactive }
    #expect(throws: APIError.self) { try console.send(line: "a\nb") }
    #expect(throws: APIError.self) { try console.send(line: String(repeating: "x", count: 1025)) }
    try console.send(line: "echo ok")
    try console.interrupt()
    try console.eof()
    trigger.finish()
    try await waitForConsole(console) { !console.active }
    #expect(console.text == "ok\n" && console.status == "Exited 17")
    #expect(throws: APIError.self) { try console.send(line: "after") }
}

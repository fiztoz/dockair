import Foundation
import Testing

@testable import DockAirCore

@Test func containerTopArgumentParsingNeverInterpretsShellSyntax() throws {
    for suffix in ["", "?ps_args=", "?ps_args=%20%09"] {
        #expect(try containerTopArguments(Request(method: "GET", uri: "/containers/test/top" + suffix)) == ["-ef"])
    }
    let query = "-o pid,ppid,user,args;touch /tmp/not-executed"
        .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!
    let arguments = try containerTopArguments(Request(method: "GET", uri: "/containers/test/top?ps_args=" + query))
    #expect(arguments == ["-o", "pid,ppid,user,args;touch", "/tmp/not-executed"])
    #expect(!containerTopScript.contains("not-executed"))
    #expect(containerTopScript.contains("exec ps \"$@\""))
    #expect(
        try containerTopArguments(Request(method: "GET", uri: "/containers/test/top?ps_args=-o%20pid,ppid,user,args"))
            == ["-o", "pid,ppid,user,args"])
}

@Test func containerTopRejectsBadOptionsBeforeAnyGuestExecution() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    for (query, status) in [
        ("ps_args=-ef&ps_args=aux", 400), ("ps_args=%00", 400),
        ("ps_args=" + String(repeating: "x", count: 4097), 400),
        ("ps_args=" + Array(repeating: "x", count: 65).joined(separator: "%20"), 400),
        ("ps_args=-o%20ppid=PID,args", 501), ("ps_args=--sort=pid", 501), ("other=true", 501),
    ] {
        let response = await gateway.handle(try Request(method: "GET", uri: "/containers/missing/top?" + query))
        #expect(response.status == status, "\(String(decoding: response.body, as: UTF8.self))")
    }
    #expect(await runtime.executionCount == 0)
    #expect(await runtime.executedCommands.isEmpty)
}

@Test func containerTopTableParsingPreservesFinalCommandAndFindsNonFirstPID() throws {
    let table = try parseContainerTop(
        Data(
            ("dockair-top:42\nUSER\tPID PPID COMMAND\n"
                + "root 1 0 sleep\u{00a0}one\targument\u{2003}kept\n"
                + "root 42 0 ps -o user,pid,ppid,args\n").utf8))
    #expect(table["Titles"] == ["USER", "PID", "PPID", "COMMAND"])
    #expect(table["Processes"] == [["root", "1", "0", "sleep\u{00a0}one argument\u{2003}kept"]])
    let empty = try parseContainerTop(Data("dockair-top:42\nPID COMMAND\n42 ps\n".utf8))
    #expect(empty["Processes"] == [])
    let single = try parseContainerTop(Data("dockair-top:42\nPID\n1\n42".utf8))
    #expect(single["Processes"] == [["1"]])
}

@Test func containerTopRejectsMissingPIDAndMalformedTables() throws {
    for output in [
        "", "PID COMMAND\n1 sleep\n", "dockair-top:0\nPID COMMAND\n1 sleep\n", "dockair-top:42\n",
        "dockair-top:42\nUSER COMMAND\nroot sleep\n", "dockair-top:42\nPID PID COMMAND\n1 1 sleep\n",
        "dockair-top:42\nPID USER COMMAND\n1 root\n", "dockair-top:42\nPID COMMAND\nwrong sleep\n",
        "dockair-top:42\nPID COMMAND\n-1 sleep\n",
    ] {
        #expect(throws: APIError.self) { try parseContainerTop(Data(output.utf8)) }
    }
}

@Test func containerTopRejectsExcessiveProcessRows() throws {
    let data = Data(("dockair-top:42\nPID COMMAND\n" + String(repeating: "1 sleep\n", count: 10001)).utf8)
    #expect(throws: APIError.self) { try parseContainerTop(data) }
}

@Test func containerTopRejectsMissingStoppedAndReplacedContainers() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory)
    let gateway = Gateway(store: store, runtime: runtime)
    #expect(await gateway.handle(try Request(method: "GET", uri: "/containers/missing/top")).status == 404)
    try #require(
        await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=top-state",
                body: JSON.object(["Image": "alpine:3.22"]).data())
        ).status == 201)
    #expect(await gateway.handle(try Request(method: "GET", uri: "/containers/top-state/top")).status == 409)
    var replaced = try await runtime.container("top-state")
    replaced["configuration"]["labels"]["io.dockair.id"] = "replacement"
    await runtime.replaceSnapshot("top-state", with: replaced)
    #expect(await gateway.handle(try Request(method: "GET", uri: "/containers/top-state/top")).status == 409)
    try await runtime.delete("top-state", force: true)
    #expect(await gateway.handle(try Request(method: "GET", uri: "/containers/top-state/top")).status == 404)
    #expect(await runtime.executionCount == 0)
}

@Test func containerTopBoundsOutputSurfacesGuestFailureAndReleasesCancelledWork() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let process = ControlledProcess()
    await runtime.holdProcess(process)
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    do {
        try #require(
            await gateway.handle(
                try Request(
                    method: "POST", uri: "/containers/create?name=top-errors",
                    body: JSON.object(["Image": "alpine:3.22"]).data())
            ).status == 201)
        try #require(
            await gateway.handle(try Request(method: "POST", uri: "/containers/top-errors/start")).status == 204)
        let request = try Request(method: "GET", uri: "/containers/top-errors/top")
        await runtime.probe(code: 1, stderr: Data("bad ps option".utf8))
        let failed = await gateway.handle(request)
        #expect(failed.status == 500)
        #expect(String(decoding: failed.body, as: UTF8.self).contains("bad ps option"))
        await runtime.probe(code: 46)
        #expect(await gateway.handle(request).status == 501)
        await runtime.probe(code: 0, output: Data(repeating: 65, count: 1_048_577))
        #expect(await gateway.handle(request).status == 502)
        await runtime.probe(code: 0, delay: .seconds(30))
        let before = await runtime.startedExecutions
        let operation = Task { await gateway.handle(request) }
        try await eventually { await runtime.startedExecutions > before }
        operation.cancel()
        _ = await operation.value
        #expect(await runtime.cancelledExecutions >= 2)  // oversize output and explicit cancellation
        await runtime.probe(code: 0, output: Data("dockair-top:42\nPID COMMAND\n1 sleep\n42 ps\n".utf8))
        #expect(await gateway.handle(request).status == 200)
        await process.finish(0)
        await gateway.closeStreams()
    } catch {
        await process.finish(0)
        await gateway.closeStreams()
        throw error
    }
}

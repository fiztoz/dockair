import Foundation
import Testing

@testable import DockAirCore

@Test func containerTopReturnsTheGuestTableWithoutItsInspectionProcess() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let process = ControlledProcess()
    await runtime.holdProcess(process)
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    do {
        let created = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=top-fixture",
                body: JSON.object(["Image": "alpine:3.22"]).data()))
        try #require(created.status == 201)
        try #require(
            await gateway.handle(try Request(method: "POST", uri: "/containers/top-fixture/start")).status == 204)
        await runtime.probe(
            code: 0,
            output: Data("dockair-top:42\nPID USER TIME COMMAND\n1 root 0:00 sleep 300\n42 root 0:00 ps -ef\n".utf8))
        let response = await gateway.handle(try Request(method: "GET", uri: "/v1.45/containers/top-fixture/top"))
        #expect(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
        if response.status == 200 {
            let table = try JSON.decode(response.body)
            #expect(table["Titles"] == ["PID", "USER", "TIME", "COMMAND"])
            #expect(table["Processes"] == [["1", "root", "0:00", "sleep 300"]])
        }
        let executed = try #require(await runtime.executedRequests.last)
        #expect(executed["Cmd"].strings == ["/bin/sh", "-c", containerTopScript, "dockair-top", "-ef"])
        #expect(executed["User"] == "0" && executed["WorkingDir"] == "/" && executed["Tty"] == false)
        #expect(executed["Env"].strings.contains("LC_ALL=C"))
        #expect(executed["Env"].strings.contains("PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"))
        await process.finish(0)
        await gateway.closeStreams()
    } catch {
        await process.finish(0)
        await gateway.closeStreams()
        throw error
    }
}

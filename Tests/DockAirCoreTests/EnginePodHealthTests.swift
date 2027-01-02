import Foundation
import Testing

@testable import DockAirCore

@Test func enginePodHealthUsesTheSelectedGuestRunAndResetsAfterRestart() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    try privateDirectory(directory + "/pods/project")
    let helper = directory + "/host.py"
    let program = #"""
        import json, pathlib, signal, sys, time
        def option(key):
            return sys.argv[sys.argv.index(key) + 1]
        root = pathlib.Path(option('--state-dir'))
        if sys.argv[1] == 'inventory':
            print((root / 'rows').read_text())
            sys.exit()
        assert root.name == 'project' and option('--generation') == 'a' * 24 and option('--service') == 'db'
        q = json.loads(pathlib.Path(option('--request-file')).read_text())
        assert sys.argv[1] == 'stream-exec' and q['command'] == ['/bin/sh', '-c', 'pg_isready -U postgres']
        assert q['expectedRunID'] == json.loads((root.parent / 'rows').read_text())[0]['runID']
        assert not q['stdin'] and not q['tty']
        def cancelled(*_):
            (root / 'cleaned').touch()
            sys.exit(137)
        signal.signal(signal.SIGTERM, cancelled)
        pathlib.Path(option('--ready-file')).touch()
        mode = (root / 'mode').read_text()
        if mode == 'timeout':
            time.sleep(30)
        print(mode, flush=True)
        sys.exit(0 if mode == 'ready' else 1)
        """#
    try Data(program.utf8).write(to: URL(fileURLWithPath: helper))
    let id = String(repeating: "f", count: 64)
    let check: JSON = [
        "Test": ["CMD-SHELL", "pg_isready -U postgres"], "Interval": 20_000_000,
        "Timeout": 200_000_000, "StartPeriod": 10_000_000_000, "StartInterval": 20_000_000, "Retries": 2,
    ]
    let receipt: JSON = [
        "id": .string(id), "name": "project-db-1", "service": "db", "project": "project",
        "created": 1, "imageID": "db-image", "member": ["namespaceOwner": "db"],
        "configuration": ["Image": "postgres", "Healthcheck": check],
    ]
    try store.update { $0.enginePodContainers[id] = receipt }
    let gateway = Gateway(store: store, runtime: FixtureRuntime(), podHostPath: helper, enginePodProject: "project")
    let rows = URL(fileURLWithPath: directory + "/pods/rows")
    let mode = URL(fileURLWithPath: directory + "/pods/project/mode")
    func publish(_ run: String, started: Date = Date(), state: String = "running") throws {
        let row: JSON = [
            "id": .string(id), "name": "project-db-1", "service": "db", "project": "project",
            "engineManaged": true, "generation": .string(String(repeating: "a", count: 24)),
            "runID": .string(run), "startedAt": .string(started.ISO8601Format(.init(includingFractionalSeconds: true))),
            "state": .string(state), "created": 1, "networkMode": "none", "command": ["postgres"],
        ]
        try JSON.array([row]).data().write(to: rows, options: .atomic)
    }
    func inspect() async throws -> JSON {
        let result = await gateway.handle(try Request(method: "GET", uri: "/containers/" + id + "/json"))
        try #require(result.status == 200)
        return try JSON.decode(result.body)
    }
    do {
        try Data("initializing".utf8).write(to: mode)
        try publish("first")
        let first = try await inspect()
        #expect(first["Config"]["Healthcheck"] == check)
        #expect(first["State"]["Health"]["Status"] == "starting")
        try await eventually { await gateway.healthStates[id]?.log.last?["ExitCode"] == 1 }
        #expect(await gateway.healthStates[id]?.failures == 0)
        try Data("ready".utf8).write(to: mode, options: .atomic)
        try await eventually { await gateway.healthStates[id]?.status == "healthy" }
        let entries = try await gateway.handle(
            Request(method: "GET", uri: "/containers/json?filters=%7B%22health%22%3A%5B%22healthy%22%5D%7D"))
        let status = try JSON.decode(entries.body).array.first?["Status"].string ?? ""
        #expect(status.wholeMatch(of: /Up (Less than a second|1 second|\d+ seconds) \(healthy\)/) != nil)
        try Data("timeout".utf8).write(to: mode, options: .atomic)
        try await eventually { await gateway.healthStates[id]?.status == "unhealthy" }
        let failed = try await inspect()["State"]["Health"]
        #expect(failed["FailingStreak"].int >= 2 && failed["Log"].array.last?["ExitCode"] == -1)
        #expect(FileManager.default.fileExists(atPath: directory + "/pods/project/cleaned"))
        try publish("second")
        let restarted = try await inspect()["State"]["Health"]
        #expect(restarted["Status"] == "starting" && restarted["FailingStreak"] == 0 && restarted["Log"].array.isEmpty)
        try publish("second", state: "exited")
        _ = try await inspect()
        #expect(await gateway.healthTasks[id] == nil)
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

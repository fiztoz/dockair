import Foundation
import Synchronization
import Testing

@testable import DockAirCore

private func podExecFixture(_ directory: String) throws -> String {
    let program = #"""
        import json, os, pathlib, sys, time
        def option(key):
            return sys.argv[sys.argv.index(key) + 1]
        root = pathlib.Path(option('--state-dir'))
        if sys.argv[1] == 'inventory':
            print((root / 'members.json').read_text())
            sys.exit()
        assert option('--generation') == '3' * 24 and option('--service') == 'app'
        if sys.argv[1] == 'resize-exec':
            assert option('--rows') == '42' and option('--cols') == '100'
            (root / option('--exec-id')).touch()
            sys.exit()
        assert sys.argv[1] == 'stream-exec'
        metadata = pathlib.Path(option('--request-file'))
        assert metadata.stat().st_mode & 0o777 == 0o600
        assert metadata.parent.stat().st_mode & 0o777 == 0o700
        q = json.loads(metadata.read_text())
        if q['command'] == ['invalid-command']:
            sys.stderr.write('cannot start fixture command')
            sys.exit(125)
        ready = pathlib.Path(option('--ready-file'))
        ready.write_bytes(b'started\n')
        if q['command'] == ['resize']:
            for _ in range(400):
                if (root / q['execID']).is_file(): sys.exit(14)
                time.sleep(0.01)
            sys.exit(1)
        assert q['command'] == ['echo', 'a b'] and q['stdin'] and not q['tty']
        assert q['workingDir'] == '/workspace' and q['user'] == '1000:1000'
        assert q['environment'] == ['VARIABLE=one two', 'REMOVE']
        while True:
            block = sys.stdin.buffer.read(8192)
            if not block: break
            sys.stdout.buffer.write(block)
        sys.stderr.buffer.write(bytes([0, 255, 2]))
        sys.exit(37)
        """#
    let path = directory + "/host.py"
    try Data(program.utf8).write(to: URL(fileURLWithPath: path))
    return path
}

@Test func podGatewayExecPreservesUnboundedBinaryStreamsAndExitStatus() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let helper = try podExecFixture(directory)
    let session = PodExecProcess(
        helper: helper, stateDirectory: directory, generation: String(repeating: "3", count: 24), service: "app",
        execID: newID())
    var payload = Data()
    let sequence = Data(UInt8.min...UInt8.max)
    for _ in 0..<8192 { payload.append(sequence) }
    let file = URL(fileURLWithPath: directory + "/input.bin")
    try payload.write(to: file)
    let input = try FileHandle(forReadingFrom: file)
    defer { try? input.close() }
    let captured = Mutex((stdout: Data(), stderr: Data(), started: false))
    let code = try await session.execute(
        request: [
            "Cmd": ["echo", "a b"], "Env": ["VARIABLE=one two", "REMOVE"], "User": "1000:1000",
            "WorkingDir": "/workspace", "AttachStdout": true, "AttachStderr": true,
        ], stdin: input, started: { _ in captured.withLock { $0.started = true } },
        output: { channel, data in
            captured.withLock { result in
                if channel == 1 { result.stdout.append(data) } else { result.stderr.append(data) }
            }
        })
    #expect(code == 37)
    let result = captured.withLock { $0 }
    #expect(result.started && result.stdout == payload && result.stderr == Data([0, 255, 2]))
}

@Test func podGatewayExecRoutesCheckStartResizeAndGeneration() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let helper = try podExecFixture(directory)
    let store = try Store(directory: directory)
    try privateDirectory(directory + "/pods/edit")
    let memberID = String(repeating: "a", count: 64)
    let members = URL(fileURLWithPath: directory + "/pods/members.json")
    let row: JSON = [
        "id": .string(memberID), "name": "edit-app-1", "service": "app", "project": "edit", "created": 1,
        "generation": .string(String(repeating: "3", count: 24)), "state": "running",
    ]
    try JSON.array([row]).data().write(to: members)
    let gateway = Gateway(store: store, runtime: FixtureRuntime(), podHostPath: helper)
    func post(_ path: String, _ body: JSON = [:]) async throws -> Response {
        await gateway.handle(try Request(method: "POST", uri: path, body: body.data()))
    }
    func create(_ name: String, tty: Bool = false) async throws -> String {
        let response = try await post(
            "/containers/edit-app-1/exec", ["Cmd": [.string(name)], "Tty": .bool(tty), "Container": .string(memberID)])
        try #require(response.status == 201, "\(String(decoding: response.body, as: UTF8.self))")
        return try JSON.decode(response.body)["Id"].string
    }
    let id = try await create("resize", tty: true)
    let start = try await post("/exec/" + id + "/start", ["Tty": true, "Detach": true])
    try #require(start.status == 200)
    let inspect = try Request(method: "GET", uri: "/exec/" + id + "/json")
    #expect(try JSON.decode(await gateway.handle(inspect).body)["Running"].bool)
    #expect(try await post("/exec/" + id + "/resize?h=42&w=100").status == 200)
    let deadline = ContinuousClock.now + .seconds(30)
    while try JSON.decode(await gateway.handle(inspect).body)["Running"].bool {
        try #require(ContinuousClock.now < deadline)
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(try JSON.decode(await gateway.handle(inspect).body)["ExitCode"].int == 14)
    let invalid = try await create("invalid-command")
    let refused = try await post("/exec/" + invalid + "/start", ["Detach": true])
    #expect(
        refused.status == 502 && String(decoding: refused.body, as: UTF8.self).contains("cannot start fixture command"))
    let stale = try await create("resize")
    try Data("[]".utf8).write(to: members)
    #expect(try await post("/exec/" + stale + "/start", ["Detach": true]).status == 404)
}

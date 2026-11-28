import Darwin
import Foundation
import Testing

@testable import DockAirCore

private let guestInotifyProbe = #"""
    import ctypes, json, os, signal, struct, time
    from pathlib import Path

    directory = Path('/.dockair-sync/content')
    signal.alarm(240)
    libc = ctypes.CDLL(None, use_errno=True)
    fd = libc.inotify_init1(os.O_CLOEXEC)
    if fd < 0:
        raise OSError(ctypes.get_errno(), 'inotify_init1')
    with open('/proof/events.jsonl', 'w', buffering=1) as proof:
        def emit(**row):
            print(json.dumps(row), file=proof, flush=True)
        try:
            # The receiver creates this directory on the initial transfer. Join its
            # actual inotify watch before allowing any host mutation under test.
            while True:
                try:
                    if (directory / 'seed').read_text() == 'initial':
                        break
                except FileNotFoundError:
                    pass
                time.sleep(0.02)
            mask = 0x100 | 0x2 | 0x8 | 0x40 | 0x80 | 0x200
            if libc.inotify_add_watch(fd, bytes(directory), mask) < 0:
                raise OSError(ctypes.get_errno(), 'inotify_add_watch')
            emit(ready=(directory / 'seed').read_text())
            while True:
                buf = os.read(fd, 65536)
                offset = 0
                while offset < len(buf):
                    wd, mask, cookie, size = struct.unpack_from('iIII', buf, offset)
                    name = os.fsdecode(buf[offset + 16:offset + 16 + size].split(b'\0', 1)[0])
                    offset += 16 + size
                    if wd == -1:
                        raise RuntimeError('inotify queue overflow')
                    try:
                        content = (directory / name).read_text()
                    except FileNotFoundError:
                        content = None
                    emit(name=name, mask=mask, cookie=cookie, content=content)
        except Exception as error:
            emit(error=repr(error))
            raise
    """#

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_GUEST_WATCH"] == "1"))
func nativeGuestFileWatchInotify() async throws {
    let environment = ProcessInfo.processInfo.environment
    let initImage = try #require(
        environment["DOCKAIR_INIT_IMAGE"], "select a cached init image with the vsock receiver")
    try #require(!initImage.isEmpty)
    let runtime = try await NativeRuntime(initImage: initImage)
    let image = "python:3.12-alpine"
    _ = try await runtime.image(initImage)
    _ = try await runtime.image(image)
    let baseline = try await capturePhase2Profile(runtime)
    let directory = try temporaryDirectory()
    let source = directory + "/source"
    let content = URL(fileURLWithPath: source + "/content", isDirectory: true)
    let proof = directory + "/proof"
    try privateDirectory(content.path)
    try privateDirectory(proof)
    try Data("initial".utf8).write(to: content.appendingPathComponent("seed"))
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let socket = directory + "/docker.sock"
    let server = try await GatewayServer.start(gateway: gateway, socket: socket)
    let name = "dockair-guest-watch-" + String(newID().prefix(10))
    let docker = ProcessRunner(binary: try executablePath("docker"))
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let dockair = ProcessRunner(binary: root.appendingPathComponent(".build/debug/dockair").path)
    let exitLog = URL(fileURLWithPath: directory + "/watch-exit")
    var watch: Task<Void, Never>?

    func observed(_ stage: String, since start: ContinuousClock.Instant, _ predicate: ([JSON]) -> Bool) async throws {
        let events = URL(fileURLWithPath: proof + "/events.jsonl")
        while ContinuousClock.now < start + .seconds(30) {
            if let text = try? String(contentsOf: exitLog, encoding: .utf8) {
                throw APIError(500, "watch exited during \(stage): \(text)")
            }
            if let text = try? String(contentsOf: events, encoding: .utf8) {
                // A concurrent host read can observe an incomplete final line.
                let rows = try text.components(separatedBy: "\n").dropLast().map { try JSON.decode(Data($0.utf8)) }
                if let failure = rows.first(where: { $0["error"] != .null }) {
                    throw APIError(500, "guest inotify failed: " + failure["error"].string)
                }
                if predicate(rows) {
                    print("guest-watch \(stage) host mutation to observed guest evidence: \(start.duration(to: .now))")
                    return
                }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let tail = (try? String(contentsOf: events, encoding: .utf8))?.suffix(2048) ?? ""
        throw APIError(504, "timed out waiting for guest inotify \(stage); guest evidence: \(tail)")
    }

    func persisted(_ rows: [JSON], name: String, content: String) -> Bool {
        rows.contains {
            $0["name"].string == name && $0["content"].string == content && ($0["mask"].int & 0x18a) != 0
        }
    }

    func cleanup() async throws {
        watch?.cancel()
        await watch?.value
        await server.stop()
        for record in store.snapshot().containers.values {
            _ = try await gateway.deleteContainer(
                Request(method: "DELETE", uri: "/containers/\(record.id)?force=true"), ref: record.id)
        }
        try #require(
            try await capturePhase2Profile(runtime) == baseline, "native inventory changed; retained \(directory)")
    }

    do {
        _ = try await docker.checked(
            [
                "--host", "unix://" + socket, "run", "-d", "--pull=never", "--name", name, "--network", "none",
                "--memory", "256m", "--cpus", "1", "--mount", "type=bind,source=\(proof),target=/proof",
                image, "python3", "-u", "-c", guestInotifyProbe,
            ], timeout: .seconds(90))
        let target = try store.container(name)
        #expect(try await runtime.container(target.runtimeName)["status"]["networks"].array.isEmpty)
        // ProcessRunner's timeout covers the full lifetime. Cancellation kills and reaps this exact process.
        watch = Task {
            do {
                let result = try await dockair.run(
                    ["watch", "--socket", socket, "--source", source, name], timeout: .seconds(180))
                let log = Data("exit \(result.code): ".utf8) + result.stdout + result.stderr
                try log.write(to: exitLog)
            } catch {
                try? Data(String(describing: error).utf8).write(to: exitLog)
            }
        }
        try await observed("initial sync and armed inotify", since: .now) { $0.contains { $0["ready"] == "initial" } }
        let item = content.appendingPathComponent("message")
        let renamed = content.appendingPathComponent("renamed")
        var start = ContinuousClock.now
        try Data("created".utf8).write(to: item)
        try await observed("create", since: start) { persisted($0, name: "message", content: "created") }
        start = .now
        try Data("edited".utf8).write(to: item)
        try await observed("edit", since: start) { persisted($0, name: "message", content: "edited") }
        start = .now
        try FileManager.default.moveItem(at: item, to: renamed)
        try await observed("rename", since: start) { rows in
            let sources = Set(
                rows.filter { $0["name"] == "message" && $0["mask"].int & 0x40 != 0 }.map { $0["cookie"].int })
            return rows.contains {
                $0["name"] == "renamed" && $0["mask"].int & 0x80 != 0 && $0["cookie"].int != 0
                    && sources.contains($0["cookie"].int) && $0["content"] == "edited"
            }
        }
        start = .now
        try Data("atomic".utf8).write(to: renamed, options: .atomic)
        try await observed("atomic save", since: start) { persisted($0, name: "renamed", content: "atomic") }
        start = .now
        try FileManager.default.removeItem(at: renamed)
        try await observed("delete", since: start) { rows in
            rows.contains { $0["name"] == "renamed" && $0["mask"].int & 0x200 != 0 && $0["content"] == .null }
        }
    } catch {
        if let result = try? await docker.run(["--host", "unix://" + socket, "logs", name], timeout: .seconds(5)) {
            print(
                "guest-watch workload log: "
                    + String(decoding: (result.stdout + result.stderr).suffix(2048), as: UTF8.self))
        }
        try await cleanup()
        print("guest-watch failure evidence retained at " + directory)
        throw error
    }
    try await cleanup()
    try FileManager.default.removeItem(atPath: directory)
}

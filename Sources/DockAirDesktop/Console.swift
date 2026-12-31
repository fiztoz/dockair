import Darwin
import DockAirCore
import Foundation
import Observation

struct Scrollback {
    private let limit: Int
    private var bytes = Data()
    private(set) var truncated = false
    var text: String { String(decoding: bytes, as: UTF8.self) }

    init(limit: Int = 256 * 1024) { self.limit = limit }

    mutating func append(_ data: Data) {
        let overflow = bytes.count + data.count - limit
        if overflow > 0 {
            truncated = true
            bytes.removeFirst(min(bytes.count, overflow))
        }
        bytes.append(data.suffix(limit))
        if truncated {
            while let byte = bytes.first, byte & 0xc0 == 0x80 { bytes.removeFirst() }
        }
    }
}

/// Docker requires a real TTY for interactive stdin. Output stays on bounded, separately drained pipes.
private struct ShellInput {
    let master: FileHandle
    let slave: FileHandle

    init() throws {
        var reader: Int32 = -1
        var writer: Int32 = -1
        var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&writer, &reader, nil, nil, &size) == 0 else {
            throw APIError(500, "Cannot allocate a terminal.")
        }
        master = FileHandle(fileDescriptor: writer, closeOnDealloc: true)
        slave = FileHandle(fileDescriptor: reader, closeOnDealloc: true)
        var attributes = termios()
        guard fcntl(reader, F_SETFD, FD_CLOEXEC) == 0, fcntl(writer, F_SETFD, FD_CLOEXEC) == 0,
            fcntl(writer, F_SETFL, O_NONBLOCK) == 0, tcgetattr(reader, &attributes) == 0
        else { throw APIError(500, "Cannot configure terminal input.") }
        cfmakeraw(&attributes)
        guard tcsetattr(reader, TCSANOW, &attributes) == 0 else {
            throw APIError(500, "Cannot configure terminal mode.")
        }
    }

    func send(_ data: Data) throws {
        let written = data.withUnsafeBytes { Darwin.write(master.fileDescriptor, $0.baseAddress, $0.count) }
        guard written == data.count else {
            throw APIError(502, "Incomplete terminal input. Session disconnected; check the container.")
        }
    }
}

extension DesktopClient {
    func stream(_ args: [String], input: FileHandle?, output: @escaping Console.Output) async throws -> Int32 {
        let cli = ProcessRunner(binary: executable, environment: environment)
        return try await cli.stream(try arguments(args), timeout: nil, stdin: input) { _, bytes in
            try await output(bytes)
        }
    }
}

@MainActor @Observable final class Console {
    enum Mode { case logs, shell }
    typealias Output = @Sendable (Data) async throws -> Void
    typealias Stream = @Sendable ([String], FileHandle?, @escaping Output) async throws -> Int32
    private(set) var mode: Mode?
    private(set) var active = false
    private(set) var status = ""
    private(set) var text = ""
    private(set) var truncated = false
    private(set) var target: Machine?
    private var input: ShellInput?
    var interactive: Bool { active && input != nil }
    @ObservationIgnored private var buffer = Scrollback()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var flush: Task<Void, Never>?
    private var generation = 0

    func start(
        _ mode: Mode, machine: Machine, inventory: @escaping @MainActor () async throws -> [Machine],
        stream: @escaping Stream
    ) {
        guard !active, machine.running, machine.id.wholeMatch(of: /[a-f0-9]{64}/) != nil else { return }
        reset()
        let ticket = generation
        self.mode = mode
        target = machine
        active = true
        status = "Connecting…"
        task = Task { [weak self] in
            do {
                let live = try await inventory()
                try Task.checkCancellation()
                guard self?.generation == ticket else { return }
                guard live.contains(where: { $0.id == machine.id && $0.name == machine.name && $0.running }) else {
                    throw APIError(409, "The container changed. Refresh and select it again.")
                }
                let terminal = mode == .shell ? try ShellInput() : nil
                let args =
                    mode == .shell
                    ? ["exec", "-it", machine.id, "/bin/sh"] : ["logs", "--follow", "--tail", "200", machine.id]
                self?.input = terminal
                self?.status = mode == .shell ? "Shell" : "Following"
                let code = try await stream(args, terminal?.slave) { [weak self] bytes in
                    try Task.checkCancellation()
                    try await self?.append(bytes, ticket: ticket)
                }
                self?.finish("Exited \(code)", ticket: ticket)
            } catch { self?.finish(error.localizedDescription, ticket: ticket) }
        }
    }

    private func append(_ bytes: Data, ticket: Int) throws {
        guard generation == ticket, active else { throw CancellationError() }
        buffer.append(bytes)
        guard flush == nil else { return }
        flush = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(75)) } catch { return }
            guard let self, self.generation == ticket else { return }
            self.publish()
        }
    }

    private func publish() {
        flush?.cancel()
        flush = nil
        text = buffer.text
        truncated = buffer.truncated
    }

    private func finish(_ result: String, ticket: Int) {
        guard generation == ticket else { return }
        publish()
        input = nil
        task = nil
        active = false
        status = result
    }

    func send(line: String) throws {
        guard line.utf8.count <= 1024,
            !line.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
            })
        else {
            throw APIError(400, "Enter one line of up to 1024 bytes without control characters.")
        }
        try write(Data((line + "\r").utf8))
    }

    func interrupt() throws { try write(Data([3])) }
    func eof() throws { try write(Data([4])) }

    private func write(_ bytes: Data) throws {
        guard active, let input else { throw APIError(409, "Shell is not connected.") }
        do { try input.send(bytes) } catch {
            stop()
            throw error
        }
    }

    func stop() {
        generation += 1
        task?.cancel()
        finish("Disconnected", ticket: generation)
    }

    func reset() {
        stop()
        target = nil
        mode = nil
        buffer = Scrollback()
        text = ""
        truncated = false
        status = ""
    }
}

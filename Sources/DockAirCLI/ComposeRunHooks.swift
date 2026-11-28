import ArgumentParser
import Darwin
import DockAirCore
import Foundation

/// Compose 5.8 starts and attaches in one operation, then joins its post_start worker.
/// Keep the Docker client on the original file descriptors so it owns raw mode, resizing,
/// detach keys and multiplexing. Capturing its pipes would change those behaviors.
func startOneOffWithHooks(
    docker: String, arguments: [String], engine: ComposeOrchestrator, service: String, id: String, attached: Bool
) async throws {
    let client = Process()
    client.executableURL = URL(fileURLWithPath: docker)
    client.arguments = arguments
    client.standardInput = FileHandle.standardInput
    client.standardOutput = FileHandle.standardOutput
    client.standardError = FileHandle.standardError
    let (termination, exit) = AsyncStream<Int32>.makeStream(bufferingPolicy: .bufferingOldest(1))
    client.terminationHandler = { child in
        exit.yield(child.terminationReason == .exit ? child.terminationStatus : 128 + child.terminationStatus)
        exit.finish()
    }
    do {
        try client.run()
    } catch {
        _ = try? await requestDaemon(socket: engine.socket, method: "DELETE", path: "/containers/" + id + "?v=1")
        throw error
    }

    // Foundation puts the child in its own process group. Hand off the controlling
    // terminal only if this command owns it. Resume a read that raced the handoff.
    let group = getpgrp()
    let child = client.processIdentifier
    let terminal =
        attached && tcgetpgrp(STDIN_FILENO) == group && getpgid(child) == child
        && setOneOffForeground(child)
    if terminal { kill(child, SIGCONT) }

    let hooks = Task {
        // Inspect the exact ID. If the workload exits straight away, or --rm removes
        // it, hook execution must fail instead of treating a missing guest as success.
        while true {
            try Task.checkCancellation()
            let finished = !client.isRunning
            let reply = try await requestDaemon(socket: engine.socket, path: "/containers/" + id + "/json")
            let body = try JSON.decode(reply.body)
            guard reply.status == 200 else { throw APIError(reply.status, body["message"].string) }
            let state = body["State"]["Status"].string
            if state == "running" { break }
            guard state == "created" else {
                throw APIError(409, "cannot run \(service) post_start hooks on a \(state) one-off")
            }
            if finished { throw APIError(409, "one-off exited before starting post_start hooks") }
            try await Task.sleep(for: .milliseconds(25))
        }
        try await engine.runPostStartHooks(service: service, container: id)
    }
    // A signal sent directly to dockair still reaches the real Docker client. A
    // terminal-generated signal goes directly to its foreground process group.
    let signals = [SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGUSR1, SIGUSR2, SIGWINCH].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler {
            if client.isRunning {
                kill(child, number)
            } else if number != SIGWINCH {
                hooks.cancel()
            }
        }
        source.resume()
        return source
    }
    defer { for source in signals { source.cancel() } }
    let status = await termination.first(where: { _ in true })
    if terminal && tcgetpgrp(STDIN_FILENO) == child { _ = setOneOffForeground(group) }
    guard let status else {
        hooks.cancel()
        throw CancellationError()
    }
    // Docker's start/guest exit status wins even when the hook also failed.
    let result = await hooks.result
    if status != 0 { throw ExitCode(status) }
    try result.get()
}

private func setOneOffForeground(_ group: pid_t) -> Bool {
    // The original group is in the background when restoring terminal ownership.
    // Block SIGTTOU on just this thread while making tcsetpgrp(3).
    var mask = sigset_t()
    var original = sigset_t()
    sigemptyset(&mask)
    sigaddset(&mask, SIGTTOU)
    guard pthread_sigmask(SIG_BLOCK, &mask, &original) == 0 else { return false }
    defer { pthread_sigmask(SIG_SETMASK, &original, nil) }
    return tcsetpgrp(STDIN_FILENO, group) == 0
}

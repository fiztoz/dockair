
// The editor may pause its output reader for longer than LinuxProcess.wait's
// three-second grace period. Keep its vsock handles alive through actual EOF.
extension LinuxProcess {
    public func setStreamConsoleSize(width: UInt16, height: UInt16) {
        self.state.withLock { state in
            state.spec.process?.consoleSize = Box(height: UInt(height), width: UInt(width))
        }
    }

    // A shell may leave a background process with inherited output handles.
    // Once the client has gone there is no sink to wait for.
    public func cancelStreamDrain() {
        self.state.withLock { $0.ioTracker?.cont.finish() }
    }

    public func waitForStreamExit() async throws -> ExitStatus {
        let exit = try await self.agent.waitProcess(id: self.id, containerID: self.owningContainer, timeoutInSeconds: nil)
        if let tracker = self.state.withLock({ $0.ioTracker }) {
            var remaining = tracker.configuredStreams
            for await _ in tracker.stream {
                remaining -= 1
                if remaining == 0 { break }
            }
            tracker.cont.finish()
            self.state.withLock { $0.ioTracker = nil }
        }
        return exit
    }
}

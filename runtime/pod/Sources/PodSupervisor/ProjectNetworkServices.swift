import Containerization
import Foundation

private struct ProjectDNSRecords: ReaderStream {
    let data: Data

    func stream() -> AsyncStream<Data> {
        AsyncStream { stream in
            stream.yield(data)
            stream.finish()
        }
    }
}

enum ProjectNetworkServices {
    static func registerDNS(
        pod: LinuxPod, id: String, root: String, helperDirectory: String, records: [String: [String]], upstream: String?
    ) async throws -> LogTail {
        let log = LogTail()
        let table = try ProjectDNSRecords(data: JSONEncoder().encode(records))
        try await pod.addContainer(id, rootfs: .block(format: "ext4", source: root, destination: "/")) { config in
            config.cpus = 1
            config.memoryInBytes = 64 * 1024 * 1024
            config.mounts.append(.share(source: helperDirectory, destination: "/tool", options: ["ro"]))
            // The host directory and binary are private to their macOS owner.
            config.process.capabilities = .init(capabilities: [.dacOverride, .netBindService])
            config.process.arguments = ["/tool/project-dns", upstream ?? ""]
            config.process.stdin = table
            config.process.stdout = log
            config.process.stderr = log
        }
        return log
    }

    static func startDNS(pod: LinuxPod, id: String, log: LogTail) async throws {
        try await pod.startContainer(id)
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if log.snapshot.0.starts(with: "project-dns ready\n".utf8) { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw Failure("project DNS listener did not become ready: " + String(decoding: log.snapshot.0, as: UTF8.self))
    }

    static func updateDNS(pod: LinuxPod, records: [String: [String]]) async throws {
        let table = try ProjectDNSRecords(data: JSONEncoder().encode(records))
        let errors = LogTail()
        let process = try await pod.execInContainer("_project-dns", processID: "dns-" + UUID().uuidString) {
            $0.arguments = ["/tool/project-dns", "--update"]
            $0.stdin = table
            $0.stderr = errors
        }
        do {
            try await process.start()
            let result = try await process.wait(timeoutInSeconds: 20)
            try await process.delete()
            try require(
                result.exitCode == 0,
                "project DNS table update failed: " + String(decoding: errors.snapshot.0.suffix(1024), as: UTF8.self))
        } catch {
            try? await process.kill(.kill)
            _ = try? await process.wait(timeoutInSeconds: 3)
            try? await process.delete()
            throw error
        }
    }
}

extension Supervisor {
    func refreshProjectDNS(from previous: [String: [String: [String]]], to desired: [String: [String: [String]]])
        async throws
    {
        var attempted: [String] = []
        do {
            for owner in previous.keys.sorted() {
                guard let table = desired[owner], table != previous[owner] else { continue }
                guard let pod = pods[owner] else { throw Failure("missing DNS namespace for " + owner) }
                attempted.append(owner)
                try await ProjectNetworkServices.updateDNS(pod: pod, records: table)
            }
        } catch {
            // The request can reach the guest even if its response is lost.
            // Restore the last attempted namespace along with the acknowledged ones.
            var failures: [String] = []
            for owner in attempted.reversed() {
                do {
                    guard let pod = pods[owner], let table = previous[owner] else {
                        throw Failure("lost DNS namespace")
                    }
                    try await ProjectNetworkServices.updateDNS(pod: pod, records: table)
                } catch { failures.append("\(owner): \(error)") }
            }
            if !failures.isEmpty {
                throw Failure("\(error); DNS rollback failed: " + failures.joined(separator: "; "))
            }
            throw error
        }
    }
}

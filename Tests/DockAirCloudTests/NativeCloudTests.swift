#if os(Linux)
    import CloudHypervisor
    import Foundation
    import Testing

    @testable import DockAirCloud

    /// No external socket or disk: start a fresh VMM and prove that guest userspace actually ran.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_CLOUD"] == "1"))
    func nativeCloudHypervisor() async throws {
        let fm = FileManager.default
        try #require(fm.isReadableFile(atPath: "/dev/kvm") && fm.isWritableFile(atPath: "/dev/kvm"), "KVM required")
        func path(_ key: String) throws -> String {
            let value = try #require(ProcessInfo.processInfo.environment[key], "Missing \(key)")
            try #require(value.hasPrefix("/") && fm.isReadableFile(atPath: value), "Invalid \(key)")
            return value
        }
        let binary = try path("DOCKAIR_TEST_VMM")
        let kernel = try path("DOCKAIR_TEST_KERNEL")
        let ramdisk = try path("DOCKAIR_TEST_INITRAMFS")
        let root = "/tmp/dockair-ch-" + UUID().uuidString
        try fm.createDirectory(atPath: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let socket = root + "/api.sock"
        let config = root + "/vm.json"
        let serial = root + "/serial.log"
        let child = Process()
        defer {
            if child.isRunning {
                Issue.record("VMM still active; inspect \(root)")
            } else {
                try? fm.removeItem(atPath: root)
            }
        }
        #if arch(arm64)
            let console = "ttyAMA0"
        #else
            let console = "ttyS0"
        #endif
        let nonce = UUID().uuidString
        let vm: [String: Any] = [
            "cpus": ["boot_vcpus": 1, "max_vcpus": 1], "memory": ["size": 536_870_912],
            "payload": [
                "kernel": kernel, "initramfs": ramdisk, "cmdline": "console=\(console) dockair.probe=\(nonce)",
            ],
            "console": ["mode": "Off"], "serial": ["mode": "File", "file": serial],
        ]
        try JSONSerialization.data(withJSONObject: vm).write(to: URL(fileURLWithPath: config))
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Set the umask only in the new process, not in the concurrent Swift test runner.
        child.arguments = ["-c", "umask 077; exec \"$@\"", "dockair-test", binary, "--api-socket", socket]
        child.environment = ["PATH": "/usr/bin:/bin"]
        child.standardInput = FileHandle.nullDevice
        try child.run()
        let session = CloudSession(socketPath: socket)
        func waitFor(_ label: String, _ condition: () throws -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(30)
            while try !condition() {
                try #require(child.isRunning && ContinuousClock.now < deadline, "Waiting for \(label)")
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        func state(_ expected: String) async throws {
            let response = try await session.perform(.status)
            let info = try JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any]
            try #require(info?["state"] as? String == expected)
        }
        func stopVMM() async throws {
            guard child.isRunning else { return }
            try CloudSocketValidator.validate(path: socket)
            let client = try CloudHypervisor.Client(socketPath: URL(fileURLWithPath: socket))
            do { try await client.vmmShutdown() } catch {
                try? await client.shutdown()
                throw error
            }
            try await client.shutdown()
            try await waitFor("VMM exit") { !child.isRunning }
        }
        do {
            try await waitFor("private API socket") { fm.fileExists(atPath: socket) }
            _ = try await session.perform(.create, configPath: config)
            try await state("Created")
            _ = try await session.perform(.boot)
            try await waitFor("guest /init marker") {
                guard fm.fileExists(atPath: serial) else { return false }
                let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: serial))
                defer { try? file.close() }
                let bytes = try file.read(upToCount: 1 << 20) ?? Data()
                return String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline).contains(
                    "DOCKAIR-READY \(nonce)")
            }
            try await state("Running")
            _ = try await session.perform(.pause)
            try await state("Paused")
            _ = try await session.perform(.resume)
            try await state("Running")
            _ = try await session.perform(.shutdown)
            try await state("Shutdown")
        } catch {
            try? await stopVMM()
            throw error
        }
        try await stopVMM()
    }
#endif

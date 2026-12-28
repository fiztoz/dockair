import Foundation
import Testing

@testable import DockAirCloud

@Test func createForwardsVMConfigOverTheUnixSocket() async throws {
    let server = try ScriptedUnixServer { _, _ in ScriptedReply(status: "204 No Content") }
    defer { server.stop() }
    let fixture = try makeConfigFile(CloudTestFixtures.validConfigJSON)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }

    let output = try await CloudSession(socketPath: server.socketPath)
        .perform(.create, configPath: fixture.file.path)
    #expect(output == "create: ok")
    let requests = server.requests
    #expect(requests.count == 1)
    let request = try #require(requests.first)
    #expect(request.method == "PUT")
    #expect(request.path == "/api/v1/vm.create")

    let raw = try JSONSerialization.jsonObject(with: request.body)
    let object = try #require(raw as? [String: Any])
    let cpus = try #require(object["cpus"] as? [String: Any])
    #expect(cpus["boot_vcpus"] as? Int == 2)
    #expect(cpus["max_vcpus"] as? Int == 2)
    let memory = try #require(object["memory"] as? [String: Any])
    #expect(memory["size"] as? Int == 536_870_912)
    let payload = try #require(object["payload"] as? [String: Any])
    #expect(payload["kernel"] as? String == "/opt/dockair-cloud-test/vmlinux")
    #expect(payload["cmdline"] as? String == "console=ttyS0")
}

@Test func unsupportedCloudFieldFailsBeforeCreate() async throws {
    let server = try ScriptedUnixServer { _, _ in ScriptedReply(status: "204 No Content") }
    defer { server.stop() }
    let json = CloudTestFixtures.validConfigJSON.replacingOccurrences(
        of: #""boot_vcpus": 2"#, with: #""boot_vcpus": 2, "unmodeled": 1"#)
    let fixture = try makeConfigFile(json)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    await #expect(throws: CloudError.self) {
        try await CloudSession(socketPath: server.socketPath).perform(.create, configPath: fixture.file.path)
    }
    #expect(server.requests.isEmpty)
}

@Test func bootSendsOneRequest() async throws {
    try await expectMutation(.boot, path: "/api/v1/vm.boot", output: "boot: ok")
}

@Test func pauseSendsOneRequest() async throws {
    try await expectMutation(.pause, path: "/api/v1/vm.pause", output: "pause: ok")
}

@Test func resumeSendsOneRequest() async throws {
    try await expectMutation(.resume, path: "/api/v1/vm.resume", output: "resume: ok")
}

@Test func shutdownSendsOneRequest() async throws {
    try await expectMutation(.shutdown, path: "/api/v1/vm.shutdown", output: "shutdown: ok")
}

@Test func statusPrintsVMInfoJSON() async throws {
    let infoJSON = """
        {"config": \(CloudTestFixtures.validConfigJSON), "state": "Paused", "memory_actual_size": 1073741824}
        """
    let server = try ScriptedUnixServer { _, _ in ScriptedReply(status: "200 OK", body: infoJSON) }
    defer { server.stop() }

    let output = try await CloudSession(socketPath: server.socketPath).perform(.status)
    let raw = try JSONSerialization.jsonObject(with: Data(output.utf8))
    let object = try #require(raw as? [String: Any])
    #expect(object["state"] as? String == "Paused")
    #expect(object["memory_actual_size"] as? Int == 1_073_741_824)
    let requests = server.requests
    #expect(requests.count == 1)
    let request = try #require(requests.first)
    #expect(request.method == "GET")
    #expect(request.path == "/api/v1/vm.info")
}

@Test func serverRejectionIsDefiniteAndNotRetried() async throws {
    let server = try ScriptedUnixServer { _, _ in
        ScriptedReply(status: "500 Internal Server Error", body: #"{"error":"kernel not found"}"#)
    }
    defer { server.stop() }
    let fixture = try makeConfigFile(CloudTestFixtures.validConfigJSON)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }

    do {
        _ = try await CloudSession(socketPath: server.socketPath)
            .perform(.create, configPath: fixture.file.path)
        Issue.record("expected serverRejected error")
    } catch let error as CloudError {
        #expect(error.exitCode == .failed)
        #expect(error.description.contains("HTTP 500"))
        #expect(error.description.contains("kernel not found"))
        #expect(error.description.contains("No retry was attempted"))
    } catch {
        Issue.record("unexpected error: \(error)")
    }
    try await Task.sleep(for: .milliseconds(150))
    #expect(server.requests.count == 1)
}

@Test func ambiguousTransportFailureDuringCreateIsReportedWithoutRetry() async throws {
    let server = try ScriptedUnixServer { _, _ in nil }
    defer { server.stop() }
    let fixture = try makeConfigFile(CloudTestFixtures.validConfigJSON)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }

    do {
        _ = try await CloudSession(socketPath: server.socketPath)
            .perform(.create, configPath: fixture.file.path)
        Issue.record("expected ambiguousOutcome error")
    } catch let error as CloudError {
        #expect(error.exitCode == .ambiguous)
        #expect(error.description.contains("outcome is unknown"))
        #expect(error.description.contains("does not retry"))
        #expect(error.description.contains("dockair-cloud status --socket \(server.socketPath)"))
    } catch {
        Issue.record("unexpected error: \(error)")
    }
    try await Task.sleep(for: .milliseconds(250))
    #expect(server.requests.count == 1)
    #expect(server.requests.first?.method == "PUT")
    #expect(server.requests.first?.path == "/api/v1/vm.create")
}

@Test func ambiguousTransportFailureDuringBootIsReportedWithoutRetry() async throws {
    let server = try ScriptedUnixServer { _, _ in nil }
    defer { server.stop() }

    do {
        _ = try await CloudSession(socketPath: server.socketPath).perform(.boot)
        Issue.record("expected ambiguousOutcome error")
    } catch let error as CloudError {
        #expect(error.exitCode == .ambiguous)
        #expect(error.description.contains("boot was sent"))
        #expect(error.description.contains("outcome is unknown"))
    } catch {
        Issue.record("unexpected error: \(error)")
    }
    try await Task.sleep(for: .milliseconds(200))
    #expect(server.requests.count == 1)
    #expect(server.requests.first?.path == "/api/v1/vm.boot")
}

@Test func statusTransportFailureIsNotAmbiguous() async throws {
    let server = try ScriptedUnixServer { _, _ in nil }
    defer { server.stop() }

    do {
        _ = try await CloudSession(socketPath: server.socketPath).perform(.status)
        Issue.record("expected transportFailure error")
    } catch let error as CloudError {
        #expect(error.exitCode == .failed)
        #expect(error.description.contains("status failed without a response"))
        #expect(error.description.contains("No retry was attempted"))
    } catch {
        Issue.record("unexpected error: \(error)")
    }
    try await Task.sleep(for: .milliseconds(150))
    #expect(server.requests.count == 1)
}

@Test func insecureSocketFailsBeforeAnyRequestIsSent() async throws {
    let server = try ScriptedUnixServer { _, _ in ScriptedReply(status: "204 No Content") }
    defer { server.stop() }
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o666],
        ofItemAtPath: server.socketPath
    )

    do {
        _ = try await CloudSession(socketPath: server.socketPath).perform(.boot)
        Issue.record("expected unsafeSocket error")
    } catch let error as CloudError {
        #expect(error.exitCode == .usage)
        #expect(error.description.contains("refusing socket"))
    } catch {
        Issue.record("unexpected error: \(error)")
    }
    #expect(server.requests.isEmpty)
}

private func expectMutation(
    _ action: CloudAction,
    path: String,
    output expectedOutput: String
) async throws {
    let server = try ScriptedUnixServer { _, _ in ScriptedReply(status: "204 No Content") }
    defer { server.stop() }

    let output = try await CloudSession(socketPath: server.socketPath).perform(action)
    #expect(output == expectedOutput)
    let requests = server.requests
    #expect(requests.count == 1)
    let request = try #require(requests.first)
    #expect(request.method == "PUT")
    #expect(request.path == path)
}

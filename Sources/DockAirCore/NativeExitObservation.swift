import ContainerAPIClient
import ContainerXPC
import Foundation

/// Queue the wait before start on one dedicated connection, and retain its reply
/// independently of when the gateway finishes inspecting and persisting the run.
final class NativeExitObservation: Sendable {
    private let client: XPCClient
    private let result: Task<Int32, any Error>

    init(containerID: String, processID: String) {
        let service = "com.apple.container.apiserver"
        let connection = xpc_connection_create_mach_service(service, nil, 0)
        client = XPCClient(connection: connection, label: service)
        let (replies, continuation) = AsyncThrowingStream<Int32, any Error>.makeStream(
            bufferingPolicy: .bufferingOldest(1))
        result = Task {
            guard let code = try await replies.first(where: { _ in true }) else { throw CancellationError() }
            return code
        }
        let request = XPCMessage(route: .containerWait)
        request.set(key: .id, value: containerID)
        request.set(key: .processIdentifier, value: processID)
        // XPCClient.send schedules its actual send in a child task. Submit here
        // synchronously so start cannot overtake the wait on this connection.
        xpc_connection_send_message_with_reply(connection, request.underlying, nil) { reply in
            do {
                guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY else {
                    throw APIError(503, "native exit observation connection closed")
                }
                let response = XPCMessage(object: reply)
                try response.error()
                continuation.yield(Int32(response.int64(key: .exitCode)))
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
    }

    deinit {
        client.close()
        result.cancel()
    }

    func start(containerID: String, processID: String) async throws {
        let request = XPCMessage(route: .containerStartProcess)
        request.set(key: .id, value: containerID)
        request.set(key: .processIdentifier, value: processID)
        try await client.send(request)
    }

    func wait() async throws -> Int32 {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let code = try await result.value
            try Task.checkCancellation()
            return code
        } onCancel: {
            // Cancelling observation must never kill the guest.
            client.close()
            result.cancel()
        }
    }
}

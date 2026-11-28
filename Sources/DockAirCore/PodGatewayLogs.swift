import Darwin
import Foundation

extension Gateway {
    func podLogs(_ member: PodGatewayMember, tail: Int?, stdout: Bool, stderr: Bool) async throws -> Response {
        let result = try await ProcessRunner(binary: "python3").run([
            "-B", try podHelperPath(), "logs", "--state-dir", store.directory + "/pods/" + member.project,
            "--service", member.service, "--generation", member.generation, "--docker-stream",
        ])
        if result.code == 3 { throw unsupported("Docker logs on this older pod supervisor; recreate the pod") }
        guard result.code == 0 else { throw conflict("Could not read logs for this pod generation") }
        let snapshot = try JSON.decode(result.stdout)
        guard let journal = Data(base64Encoded: snapshot["journal"].string), journal.count <= 512 * 1024,
            case .integer(let dropped) = snapshot["dropped"], dropped >= 0
        else { throw APIError(502, "Invalid pod log snapshot") }
        return Response(
            contentType: "application/vnd.docker.raw-stream",
            headers: ["X-DockAir-Log-Streams": "separate", "X-DockAir-Log-Bytes-Dropped": String(dropped)]
        ) { output in
            // The supervisor's bounded snapshot uses the same journal format as
            // stock logs, including exact tail offsets across both descriptors.
            guard let file = tmpfile() else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { fclose(file) }
            let handle = FileHandle(fileDescriptor: fileno(file), closeOnDealloc: false)
            try handle.write(contentsOf: journal)
            try handle.seek(toOffset: 0)
            let reader = ContainerLogReader(handle: handle, separated: true)
            try reader.seek(lines: tail, snapshot: true)
            try await reader.copy(to: output, stdout: stdout, stderr: stderr, tty: false) { false }
        }
    }
}

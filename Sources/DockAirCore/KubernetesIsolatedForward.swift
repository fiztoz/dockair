import Darwin
import Foundation

// No network attachment or host-side destination lookup. Only the validated port is variable.
private let relayScript = #"""
    import os, socket, sys, threading
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(5)
    s.connect(('127.0.0.1', int(sys.argv[1])))
    s.settimeout(None)
    def upload():
        try:
            while data := os.read(0, 32768):
                s.sendall(data)
            s.shutdown(socket.SHUT_WR)
        except OSError:
            os._exit(1)
    threading.Thread(target=upload, daemon=True).start()
    while data := s.recv(32768):
        view = memoryview(data)
        while view:
            view = view[os.write(1, view):]
    """#

extension Kubernetes {
    public func isolatedForward(
        _ name: String, pod: String, ports: String, ready: @Sendable (String) -> Void
    ) async throws {
        let (host, target) = try KubernetesForward.parsePorts(ports)
        try prepare(readOnly: true)
        let original = try record(name)
        guard let job = original.isolated, job.name == pod, job.created != nil, runtime.podVM?.prepareExec != nil else {
            throw conflict("expected an active isolated job for this Pod")
        }
        try await checkExecTarget(name, original, job)
        // FileHandle.nullDevice has no descriptor to transfer through XPC.
        let errors = try FileHandle(forWritingTo: URL(fileURLWithPath: "/dev/null"))
        defer { try? errors.close() }
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { throw APIError(502, "could not open a loopback listener") }
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = UInt16(host).bigEndian
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                Darwin.bind(listener, pointer, size) == 0 && listen(listener, 4) == 0
                    && getsockname(listener, pointer, &size) == 0
            }
        }
        guard bound, fcntl(listener, F_SETFD, FD_CLOEXEC) == 0, fcntl(listener, F_SETFL, O_NONBLOCK) == 0 else {
            throw conflict("could not listen on 127.0.0.1:\(host)")
        }
        ready("127.0.0.1:\(UInt16(bigEndian: address.sin_port)) -> \(pod):\(target)")
        var nextCheck = ContinuousClock.now + .seconds(2)
        while true {
            try Task.checkCancellation()
            if ContinuousClock.now >= nextCheck {
                try await checkExecTarget(name, original, job)
                nextCheck = .now + .seconds(2)
            }
            let fd = Darwin.accept(listener, nil, nil)
            guard fd >= 0 else {
                guard errno == EAGAIN || errno == EINTR || errno == ECONNABORTED else {
                    throw APIError(502, "isolated forward could not accept a connection")
                }
                try await Task.sleep(for: .milliseconds(50))
                continue
            }
            let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer {
                // A client may already have sent FIN. On macOS SHUT_RDWR can then fail
                // with ENOTCONN without sending our FIN through the shared XPC socket.
                shutdown(fd, SHUT_WR)
                try? stream.close()
            }
            var on: Int32 = 1
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, 0) == 0,
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0
            else { throw APIError(502, "could not configure isolated forward stream") }
            let command = ["/usr/local/bin/python3", "-I", "-S", "-c", relayScript, String(target)]
            let request = IsolatedExecRequest(command: command, stdin: stream, stdout: stream, stderr: errors)
            let code = try await runIsolatedExec(name, original, job, request)
            guard code == 0 else {
                throw APIError(502, "isolated relay exited \(code); check guest Python and 127.0.0.1:\(target)")
            }
        }
    }
}

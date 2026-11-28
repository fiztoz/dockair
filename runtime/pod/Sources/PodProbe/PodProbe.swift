import Containerization
import Foundation

private struct ProbeError: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description = text }
}

private final class Output: Writer, @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    func write(_ data: Data) throws { lock.withLock { bytes.append(data) } }
    func close() throws {}
    var text: String { lock.withLock { String(decoding: bytes, as: UTF8.self) } }
}

@main
enum PodProbe {
    static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data("Pod experiment failed: \(error)\n".utf8))
            exit(1)
        }
    }

    static func run() async throws {
        let args = CommandLine.arguments
        guard args.count == 5, let uuid = UUID(uuidString: args[4]) else {
            throw ProbeError("expected private disk directory, kernel, boot log and UUID")
        }
        let work = URL(fileURLWithPath: args[1], isDirectory: true)
        let nonce = uuid.uuidString
        func root(_ name: String, readOnly: Bool = false) -> Mount {
            .block(
                format: "ext4", source: work.appendingPathComponent(name).path, destination: "/",
                options: readOnly ? ["ro"] : [])
        }
        let manager = VZVirtualMachineManager(
            kernel: Kernel(path: URL(fileURLWithPath: args[2]), platform: .linuxArm),
            initialFilesystem: root("init.ext4", readOnly: true))
        let pod = try LinuxPod("cold-\(nonce)", vmm: manager, vm: .init(cpus: 1, memoryInBytes: 512 * 1024 * 1024)) {
            config in
            config.shareProcessNamespace = false
            config.interfaces = []
            config.bootLog = .file(path: URL(fileURLWithPath: args[3]), append: false)
        }
        let selfID = """
            cat /proc/sys/kernel/random/boot_id
            readlink /proc/self/ns/pid
            readlink /proc/self/ns/net
            readlink /proc/self/ns/mnt
            """
        let server = """
            mkdir /probe-www
            echo \(nonce) >/server-only
            { cat /server-only
            \(selfID)
            } >/probe-www/proof
            exec /usr/local/bin/python3 -u - <<'PY'
            import http.server, os, socket, threading
            os.chdir("/probe-www")
            httpd = http.server.HTTPServer(("127.0.0.1", 18173), http.server.SimpleHTTPRequestHandler)
            udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            udp.bind(("127.0.0.1", 18174))
            def respond():
                while True:
                    data, sender = udp.recvfrom(128)
                    if data == b"ping-\(nonce)":
                        udp.sendto(b"pong-\(nonce)", sender)
            threading.Thread(target=respond, daemon=True).start()
            httpd.serve_forever()
            PY
            """
        let client = """
            test ! -e /server-only
            test ! -e /probe-www/proof
            echo \(nonce) >/client-only
            /usr/local/bin/python3 -u - <<'PY'
            import http.client, socket, sys, time
            end = time.monotonic() + 8
            while True:
                http = http.client.HTTPConnection("127.0.0.1", 18173, timeout=1)
                try:
                    http.request("GET", "/proof")
                    response = http.getresponse()
                    assert response.status == 200
                    sys.stdout.buffer.write(response.read())
                    break
                except (ConnectionRefusedError, TimeoutError):
                    if time.monotonic() >= end:
                        raise
                    time.sleep(0.05)
                finally:
                    http.close()
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
                udp.settimeout(3)
                udp.connect(("127.0.0.1", 18174))
                udp.send(b"ping-\(nonce)")
                assert udp.recv(128) == b"pong-\(nonce)"
            PY
            \(selfID)
            """
        let output = Output()
        let error = Output()
        try await pod.addContainer("server", rootfs: root("server.ext4")) { config in
            config.cpus = 1
            config.memoryInBytes = 192 * 1024 * 1024
            config.process.arguments = ["/bin/sh", "-ec", server]
            config.process.stderr = error
        }
        try await pod.addContainer("client", rootfs: root("client.ext4")) { config in
            config.cpus = 1
            config.memoryInBytes = 192 * 1024 * 1024
            config.process.arguments = ["/bin/sh", "-ec", client]
            config.process.stdout = output
            config.process.stderr = error
        }
        let begin = DispatchTime.now().uptimeNanoseconds
        func ms() -> Double { Double(DispatchTime.now().uptimeNanoseconds - begin) / 1e6 }
        do {
            try await pod.create()
            let boot = ms()
            try await pod.startContainer("server")
            let serverStarted = ms()
            try await pod.startContainer("client")
            let clientStarted = ms()
            let status = try await pod.waitContainer("client", timeoutInSeconds: 15)
            let ready = ms()
            let proof = output.text.split(separator: "\n").map(String.init)
            guard status.exitCode == 0, proof.count == 9, proof[0] == nonce,
                UUID(uuidString: proof[1]) != nil, proof[1] == proof[5],
                proof[2].hasPrefix("pid:["), proof[6].hasPrefix("pid:["), proof[2] != proof[6],
                proof[3].hasPrefix("net:["), proof[3] == proof[7],
                proof[4].hasPrefix("mnt:["), proof[8].hasPrefix("mnt:["), proof[4] != proof[8]
            else {
                throw ProbeError(
                    "invalid HTTP or namespace proof, exit \(status.exitCode), stdout=\(output.text), stderr=\(error.text)"
                )
            }
            let reverse = try await pod.execInContainer("server", processID: "root-isolation") { config in
                config.arguments = [
                    "/bin/sh", "-ec", "test ! -e /client-only && test \"$(cat /server-only)\" = \(nonce)",
                ]
                config.stderr = error
            }
            try await reverse.start()
            let reverseStatus = try await reverse.wait(timeoutInSeconds: 5)
            try await reverse.delete()
            guard reverseStatus.exitCode == 0 else { throw ProbeError("server root isolation failed") }
            try await pod.stop()
            let receipt: [String: Any] = [
                "nonce": nonce, "linux_boot_id": proof[1], "server_pidns": proof[2], "client_pidns": proof[6],
                "shared_netns": proof[3], "server_mntns": proof[4], "client_mntns": proof[8],
                "reciprocal_root_isolation": true, "pod_stopped": true, "http_loopback": "127.0.0.1:18173",
                "udp_loopback": "127.0.0.1:18174",
                "vm_boot_ms": boot, "server_started_ms": serverStarted, "client_started_ms": clientStarted,
                "tcp_udp_readiness_and_client_exit_ms": ready,
            ]
            let data = try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys])
            print(String(decoding: data, as: UTF8.self))
        } catch let failure {
            try? await pod.stop()
            throw failure
        }
    }
}

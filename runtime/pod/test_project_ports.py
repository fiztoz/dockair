"""Exercise native project TCP publishing with real macOS loopback sockets."""
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
import unittest


class ProjectPorts(unittest.TestCase):
    def test_publish_duplex_and_exclusive_bind(self):
        source = Path(__file__).resolve().parent / "Sources/PodSupervisor/ProjectNetworkServicesTCP.swift"
        with tempfile.TemporaryDirectory() as tmp, socket.socket() as backend:
            harness = Path(tmp) / "main.swift"
            harness.write_text("""
import Foundation
struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}
do {
    let publisher = try ProjectPortPublisher.start(
        hostIP: "127.0.0.1", hostPort: UInt16(CommandLine.arguments[1])!,
        guestIP: "127.0.0.1", guestPort: UInt16(CommandLine.arguments[2])!)
    FileHandle.standardOutput.write(Data("\\(publisher.port)\\n".utf8))
    _ = readLine()
    publisher.stop()
} catch {
    FileHandle.standardError.write(Data("\\(error)\\n".utf8))
    exit(1)
}
""")
            binary = Path(tmp) / "publish"
            subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-module-cache-path", Path(tmp)/"modules",
                            harness, source, "-o", binary], check=True)
            backend.bind(("127.0.0.1", 0))
            backend.listen()
            target = str(backend.getsockname()[1])
            with subprocess.Popen([binary, "0", target], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as worker:
                try:
                    public = int(worker.stdout.readline())
                    self.assertGreater(public, 0)
                    conflict = subprocess.run([binary, str(public), target], input=b"", capture_output=True, timeout=15)
                    self.assertEqual(conflict.returncode, 1)
                    self.assertIn(b"bind TCP", conflict.stderr)

                    def reply_after_fin():
                        with backend.accept()[0] as peer, peer.makefile("rb") as data:
                            peer.settimeout(10)
                            peer.sendall(data.read()[::-1])

                    thread = threading.Thread(target=reply_after_fin, daemon=True)
                    thread.start()
                    payload = bytes(range(256)) * 16384
                    with socket.create_connection(("127.0.0.1", public), timeout=10) as client:
                        client.sendall(payload)
                        client.shutdown(socket.SHUT_WR)
                        with client.makefile("rb") as data:
                            self.assertEqual(data.read(), payload[::-1])
                    thread.join(2)
                    self.assertFalse(thread.is_alive())
                finally:
                    worker.communicate(b"\n", timeout=5)
            self.assertEqual(worker.returncode, 0)
            # After down the same fixed port can be acquired by another generation.
            fixed = subprocess.run([binary, str(public), target], input=b"\n", capture_output=True, timeout=15)
            self.assertEqual(fixed.returncode, 0, fixed.stderr)
            self.assertEqual(int(fixed.stdout), public)


if __name__ == "__main__":
    unittest.main()

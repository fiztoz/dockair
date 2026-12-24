"""A timed-out health check keeps its control socket until the guest acknowledges cleanup."""
import array
import json
import os
from pathlib import Path
import select
import signal
import socket
import subprocess
import sys
import tempfile
import unittest

import host


class ProbeCancellationTests(unittest.TestCase):
    def test_termination_waits_for_guest_cleanup_reply(self):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
            root = Path(tmp)
            path = root / "control.sock"
            host.save(root / "request", {"command": ["probe"], "expectedRunID": "one"})
            program = """
from pathlib import Path
from types import SimpleNamespace
import sys
from host import load
from stream_exec import execute
root = Path(sys.argv[1])
args = SimpleNamespace(request_file=root / 'request', ready_file=None, service='db', generation='current')
sys.exit(execute(root / 'control.sock', args, load))
"""
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
                server.bind(str(path))
                server.settimeout(5)
                server.listen()
                child = subprocess.Popen([sys.executable, "-B", "-c", program, tmp], cwd=Path(__file__).parent,
                                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
                try:
                    conn, _ = server.accept()
                    with conn, conn.makefile("rb") as reader:
                        conn.settimeout(5)
                        header = json.loads(reader.readline())
                        self.assertEqual((header["expectedIncarnation"], header["expectedRunID"]), ("current", "one"))
                        conn.sendall(b'{"ok":true}\n')
                        message, rights, _, _ = conn.recvmsg(1, socket.CMSG_SPACE(3 * array.array("i").itemsize))
                        self.assertEqual(message, b"F")
                        for level, kind, data in rights:
                            if (level, kind) == (socket.SOL_SOCKET, socket.SCM_RIGHTS):
                                for fd in array.array("i", data):
                                    os.close(fd)
                        conn.sendall(b'{"ok":true,"started":true}\n')
                        # Python acts on a signal that lands just before a blocking recv only after the
                        # recv returns. This early, one SIGTERM can go unnoticed.
                        for _ in range(4):
                            child.send_signal(signal.SIGTERM)
                            if select.select([conn], [], [], 1)[0]:
                                break
                        self.assertEqual(reader.read(1), b"")
                        self.assertIsNone(child.poll())
                        conn.sendall(b'{"ok":true,"exitCode":137}\n')
                    self.assertEqual(child.wait(timeout=5), 137, child.stderr.read())
                finally:
                    if child.poll() is None:
                        child.kill()
                        child.wait()
                    child.stderr.close()

"""Run the Compose workload and its loopback-only forwarding probe in one process."""

from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import runpy
import sys
from threading import Thread
from uuid import uuid4


class ProofHandler(SimpleHTTPRequestHandler):
    listener_id = str(uuid4())

    def end_headers(self):
        self.send_header("X-DockAir-Listener", self.listener_id)
        self.send_header("Cache-Control", "no-store")
        super().end_headers()


proof_dir = Path("/tmp/dockair-editor-forward")
proof_dir.mkdir(mode=0o700, exist_ok=True)
with ThreadingHTTPServer(
    ("127.0.0.1", int(sys.argv[1])), partial(ProofHandler, directory=proof_dir)
) as proof:
    Thread(target=proof.serve_forever, daemon=True).start()
    runpy.run_path("/app/app.py", run_name="__main__")

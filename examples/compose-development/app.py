import json
import subprocess
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


def query(sql):
    return subprocess.check_output(
        ["psql", "--no-psqlrc", "--quiet", "--tuples-only", "--no-align", "--set", "ON_ERROR_STOP=1", "--command", sql],
        text=True,
        timeout=5,
    ).strip()


deadline = time.monotonic() + 30
while True:
    try:
        query("CREATE TABLE IF NOT EXISTS visits (id integer PRIMARY KEY, total integer NOT NULL)")
        query("INSERT INTO visits VALUES (1, 0) ON CONFLICT DO NOTHING")
        break
    except (OSError, subprocess.SubprocessError):
        if time.monotonic() >= deadline:
            raise
        time.sleep(1)


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        try:
            if self.path == "/health":
                query("SELECT 1")
                body = {"ready": True}
            elif self.path == "/":
                body = {"message": Path("message.txt").read_text().strip(), "visits": int(query("SELECT total FROM visits WHERE id = 1"))}
            else:
                self.send_error(404)
                return
            self.respond(body)
        except (OSError, ValueError, subprocess.SubprocessError):
            self.send_error(503, "Database unavailable")

    def do_POST(self):
        if self.path != "/visits":
            self.send_error(404)
            return
        try:
            self.respond({"visits": int(query("UPDATE visits SET total = total + 1 WHERE id = 1 RETURNING total"))})
        except (ValueError, subprocess.SubprocessError):
            self.send_error(503, "Database unavailable")

    def respond(self, body):
        encoded = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(encoded)))
        self.end_headers()
        self.wfile.write(encoded)


ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()

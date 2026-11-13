"""HTTP worker started by the dev server; one process per code generation.

The worker serves two kinds of routes:

* ``/health`` and ``/state`` belong to this read-only runtime and work before
  any application code has been synced. ``/state`` reports the boot token,
  worker generation and pid, the loaded code version, the last migration run's
  status, applied migrations and the persisted note and counter values, so a
  verifier can tell a worker reload, a container restart and a recreated
  container apart.
* Every other route is handled by ``routes.py`` from the synced source
  directory, imported once when this worker starts. Edited code therefore
  needs a new worker, which the dev server provides.

Each request opens its own PostgreSQL and Redis connections by service name.
"""

import contextlib
import json
import os
import sys
import traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from stackdb import PostgresError, ProtocolError, RedisError, connect_postgres, connect_redis

APP_ROOT = os.environ.get("APP_ROOT", "/tmp/app")
PORT = int(os.environ.get("APP_PORT", "8080"))
BOOT_TOKEN = os.environ.get("BOOT_TOKEN", "")
GENERATION = int(os.environ.get("WORKER_GENERATION", "0"))
RELOADER = os.environ.get("RELOADER", "unavailable")
MIGRATION_STATUS = os.environ.get("MIGRATION_STATUS", "ok")
MAX_BODY = 64 * 1024
SERVICE_ERRORS = (OSError, PostgresError, ProtocolError, RedisError)

sys.path.insert(0, os.path.join(APP_ROOT, "src"))
routes = None
CODE_ERROR = None
try:
    import routes  # noqa: E402  synced application code
except ModuleNotFoundError as error:
    if error.name != "routes":
        CODE_ERROR = "ModuleNotFoundError"
        traceback.print_exc()
except Exception as error:  # an edit in progress must not stop the server
    CODE_ERROR = type(error).__name__
    traceback.print_exc()


@contextlib.contextmanager
def services():
    with connect_postgres() as db, connect_redis() as cache:
        yield db, cache


def table_exists(db, name):
    return db.execute("SELECT to_regclass($1) IS NOT NULL", [name])[0][0] == "t"


def state():
    with services() as (db, cache):
        migrations = []
        if table_exists(db, "public.schema_migrations"):
            migrations = [
                {"version": version, "appliedAt": applied}
                for version, applied in db.execute(
                    "SELECT version, applied_at::text FROM schema_migrations ORDER BY version"
                )
            ]
        notes = None
        if table_exists(db, "public.notes"):
            notes = int(db.execute("SELECT count(*) FROM notes")[0][0])
        created = cache.command("GET", "notes:created")
    return {
        "boot": BOOT_TOKEN,
        "generation": GENERATION,
        "pid": os.getpid(),
        "reloader": RELOADER,
        "code": getattr(routes, "VERSION", None) if routes is not None else None,
        "codeError": CODE_ERROR,
        "migrationStatus": MIGRATION_STATUS,
        "migrations": migrations,
        "notes": notes,
        "created": int(created) if created is not None else 0,
    }


class Handler(BaseHTTPRequestHandler):
    server_version = "compose-stack-worker"

    def do_GET(self):
        self.dispatch("GET")

    def do_POST(self):
        self.dispatch("POST")

    def dispatch(self, method):
        try:
            if method == "GET" and self.path == "/health":
                with services() as (db, cache):
                    db.execute("SELECT 1")
                    if cache.command("PING") != "PONG":
                        raise RedisError("unexpected PING reply")
                self.respond(200, {"ready": True})
            elif method == "GET" and self.path == "/state":
                self.respond(200, state())
            elif routes is None:
                self.respond(503, {"error": "application code is not loaded", "codeError": CODE_ERROR})
            else:
                payload = self.read_json() if method == "POST" else None
                with services() as (db, cache):
                    status, body = routes.handle(method, self.path, payload, db, cache)
                self.respond(status, body)
        except ValueError:
            self.respond(400, {"error": "invalid request"})
        except SERVICE_ERRORS as error:
            self.respond(503, {"error": "service unavailable", "kind": type(error).__name__})

    def read_json(self):
        length = int(self.headers.get("Content-Length") or 0)
        if not 0 <= length <= MAX_BODY:
            raise ValueError("request body is too large")
        payload = json.loads(self.rfile.read(length) or b"{}")
        if not isinstance(payload, dict):
            raise ValueError("request body must be a JSON object")
        return payload

    def respond(self, status, body):
        encoded = json.dumps(body, sort_keys=True).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(encoded)))
        self.end_headers()
        self.wfile.write(encoded)

    def log_message(self, *_):
        pass


if __name__ == "__main__":
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    server.daemon_threads = True
    server.serve_forever()

import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from stackdb import PostgresError, ProtocolError, RedisError, connect_postgres, connect_redis


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.serve()

    def do_POST(self):
        self.serve()

    def serve(self):
        try:
            if self.command == "GET" and self.path == "/health":
                with connect_postgres(timeout=2) as db, connect_redis(timeout=2) as cache:
                    row = db.execute("SELECT 1")
                    pong = cache.command("PING")
                if row != [("1",)] or pong != "PONG":
                    raise ProtocolError("unexpected backend response")
                self.respond(200, {"status": "ok", "platform": "Apple Container / MicroVM",
                                   "postgres": int(row[0][0]), "redis": pong})
            elif self.path == "/visits":
                with connect_redis(timeout=2) as cache:
                    count = cache.command("INCR" if self.command == "POST" else "GET", "opossum:visits")
                self.respond(200, {"visits": int(count or 0)})
            else:
                self.respond(404, {"error": "unknown route"})
        except (OSError, PostgresError, ProtocolError, RedisError, ValueError):
            self.respond(503, {"error": "backend unavailable"})

    def respond(self, status, payload):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", 5000), Handler).serve_forever()

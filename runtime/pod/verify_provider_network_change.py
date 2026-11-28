"""Recreate a shared network namespace and verify service identity and an unrelated open socket."""
import json
import secrets
import socket
import time
from textwrap import dedent

from verification_gateway import require


def verify_group(model, project, run, client, marker, sql_client, restart_gateway):
    base = model.read_text()
    require(base.count("      - .:/workspace\n") == 1 and base.endswith("  pgdata:\n"), "Unexpected app mounts in the example")
    require(base.count("      PGHOST: 127.0.0.1\n") == 1, "Unexpected database host in the example")
    base = base.replace("      PGHOST: 127.0.0.1\n", "      PGHOST: localhost\n")
    base = base.replace("      - .:/workspace\n", "      - .:/workspace\n      - appdata:/appstate\n") + "  appdata:\n"
    base = base.replace("\n  db:\n", """
  db:
    healthcheck:
      test: ["CMD", "pg_isready", "-U", "developer", "-d", "workspace"]
      interval: 2s
      timeout: 2s
      start_period: 20s
      retries: 3
""").replace("\n  app:\n", """
  app:
    depends_on:
      db:
        condition: service_healthy
        restart: true
""")
    peer = """
  peer:
    image: python:3.12-alpine
    command: ["python", "-u", "-c", ECHO_SCRIPT]
    ports: ["127.0.0.1::8080"]
    networks: [other]
  client:
    image: python:3.12-alpine
    command: ["sleep", "infinity"]
    networks: [default]
networks:
  default: {}
  other: {}
"""
    echo_script = dedent("""\
        import socketserver
        class Echo(socketserver.StreamRequestHandler):
            def handle(self):
                for line in self.rfile:
                    self.wfile.write(line)
        with socketserver.ThreadingTCPServer(('0.0.0.0', 8080), Echo) as server:
            server.serve_forever()
    """)
    peer = peer.replace("ECHO_SCRIPT", json.dumps(echo_script))
    def write(network):
        require(base.count("\n  db:\n") == 1 and base.count("\nvolumes:\n") == 1, "Expected the two-service example")
        model.write_text(base.replace("\n  db:\n", "\n  db:\n    networks: [" + network + "]\n")
                         .replace("\nvolumes:\n", peer + "volumes:\n"))

    def compose(*args, **options):
        return run(client, "compose", "-p", project, "-f", model, *args, timeout=540, **options)

    def row(service):
        r, = json.loads(run("docker", "inspect", project + "-" + service + "-1").stdout)
        require(r["Config"]["Labels"]["com.docker.compose.project"] == project and
                r["Config"]["Labels"]["com.docker.compose.service"] == service and r["State"]["Running"],
                "Unexpected identity or state for " + service)
        return r

    def probe(cid, *args):
        return run("docker", "exec", cid, *args).stdout.decode().strip()

    def sql(app, query, *args):
        return json.loads(probe(app, "python", "-c", sql_client, query, *args))

    def ready(app):
        limit = time.monotonic() + 60
        while True:
            try:
                if sql(app, "select 1") == [["1"]]:
                    return
            except RuntimeError:
                if time.monotonic() >= limit:
                    raise
            require(time.monotonic() < limit, "Timed out waiting for authenticated database query")
            time.sleep(0.4)

    def identity(network):
        db, app = (row(s) for s in ("db", "app"))
        require(app["HostConfig"]["NetworkMode"] == "container:" + db["Id"], "Stale database namespace binding")
        require(set(db["NetworkSettings"]["Networks"]) == {project + "_" + network}, "Wrong database network")
        ns = ["sh", "-ec", "cat /proc/sys/kernel/random/boot_id; readlink /proc/self/ns/net"]
        boot = probe(db["Id"], *ns)
        require(boot == probe(app["Id"], *ns), "Database and app should share the VM and network namespace")
        return db["Id"], app["Id"], boot

    def healthy():
        limit = time.monotonic() + 45
        while True:
            health = row("db")["State"].get("Health", {})
            if health.get("Status") == "healthy" and any(
                    h.get("ExitCode") == 0 and "accepting connections" in h.get("Output", "") for h in health.get("Log", [])):
                return
            require(time.monotonic() < limit, "PostgreSQL never reported its successful readiness check")
            time.sleep(0.4)

    write("default")
    (model.parent / "cleanup-compose.yaml").write_text(model.read_text())
    compose("up", "-d")
    original = identity("default")
    healthy()
    ready(original[1])
    sql(original[1], "create table proof (value text)")
    sql(original[1], "insert into proof values ($1)", marker)
    probe(original[1], "sh", "-ec", 'printf %s "$1" > /appstate/marker', "sh", marker)
    bystanders = {s: row(s)["Id"] for s in ("peer", "client")}
    port = int(row("peer")["NetworkSettings"]["Ports"]["8080/tcp"][0]["HostPort"])
    with socket.create_connection(("127.0.0.1", port), timeout=10) as conn, conn.makefile("rwb", buffering=0) as stream:
        def echo():
            nonce = secrets.token_hex(16).encode() + b"\n"
            stream.write(nonce)
            require(stream.readline() == nonce, "Unrelated service lost its original TCP connection")
        echo()
        write("other")
        refusal = compose("up", "-d", "--no-deps", "db", check=False)
        require(refusal.returncode != 0 and b"namespace" in refusal.stderr.lower() and
                identity("default") == original and sql(original[1], "select value from proof") == [[marker]],
                "Unselected running follower or database changed during targeted up")
        generations = [original]
        for network in ("other", "default"):
            write(network)
            if network == "default" and client == "docker":
                # Finish Docker's create/rename phase, then reopen the gateway before either
                # replacement starts. The receipts must continue to refer to the same new pair.
                compose("create", "--no-build")
                restart_gateway()
                echo()
            compose("up", "-d")
            now = identity(network)
            healthy()
            require(all(all(before[i] != now[i] for i in range(3)) for before in generations),
                    "Namespace recreation needs new provider, follower, and VM identities")
            ready(now[1])
            require(sql(now[1], "select value from proof") == [[marker]], "Lost committed row")
            require(probe(now[1], "cat", "/appstate/marker") == marker, "Lost the follower's named volume")
            token = secrets.token_hex(16)
            probe(now[1], "sh", "-ec", 'printf %s "$1" > /workspace/updated-bind', "sh", token)
            require((model.parent / "updated-bind").read_text() == token, "Replacement app lost its writable workspace")
            for name, cid in bystanders.items():
                same = (name == "peer") == (network == "other")
                require(row(name)["Id"] == cid, "Unexpected restart of " + name)
                check = ("import socket;socket.create_connection(('db',5432),timeout=3).close()" if same else
                         "import socket\ntry: socket.getaddrinfo('db',5432)\nexcept socket.gaierror as e: assert e.errno==socket.EAI_NONAME\nelse: raise RuntimeError('disjoint database resolves')")
                probe(cid, "python", "-c", check)
            for retired in generations[-1][:2]:
                require(run("docker", "inspect", retired, check=False).returncode != 0, "Retired group member is still visible")
            echo()
            generations.append(now)
            restart_gateway()
            compose("up", "-d")
            require(identity(network) == now, "Repeated up changed the VM or container identities")
            healthy()
            echo()
    compose("down", "--remove-orphans", "--volumes")
    return {"shared_namespace_generations": len(generations), "database_volume_retained": True,
            "follower_volume_retained": True, "shared_workspace_writable": True, "database_health_restored": True,
            "unrelated_tcp_connection_retained": True, "running_follower_protected": True, "gateway_restart": True}

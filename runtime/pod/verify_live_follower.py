"""Verify Compose service membership while an existing guest SQL session stays connected."""
import json
import secrets
import time

from verification_gateway import require


MONITOR = '''from pathlib import Path
import json,time
from stackdb import connect_postgres
root = Path("/workspace")
challenge = root / "session-challenge"
while not challenge.exists():
    time.sleep(0.1)
with connect_postgres() as db, (root / "session-proofs").open("a", buffering=1) as proof:
    while True:
        lines = challenge.read_text().splitlines()
        nonce = lines[-1] if lines else ""
        rows = db.execute("select pg_backend_pid()::text,pg_postmaster_start_time()::text,value from installed_proof")
        proof.write(json.dumps([nonce, rows]) + "\\n")
        time.sleep(0.2)
'''


def prepare_monitor(model):
    (model.parent / "monitor.py").write_text(MONITOR)
    command = 'echo editor-ready && exec sleep infinity'
    original = model.read_text()
    require(original.count(command) == 1, "Expected the app entrypoint in the example")
    model.write_text(original.replace(command, "python -u /workspace/monitor.py & exec sleep infinity"))


def leave_orphan(model, compose):
    original = model.read_text()
    # Removing the service from the file models a developer deleting the
    # diagnostics sidecar from their checkout before running project teardown.
    sidecar = """
  observer:
    image: python:3.12-alpine
    network_mode: service:db
    command: ["sleep", "infinity"]
"""
    model.write_text(original.replace("\nvolumes:\n", sidecar + "\nvolumes:\n"))
    try:
        compose("up", "-d", "observer", timeout=300)
        cid = compose("ps", "-q", "observer").stdout.decode().strip()
        require(len(cid) == 64, "Missing the new sidecar before YAML removal")
        return cid
    finally:
        model.write_text(original)


def session_probe(checkout, marker):
    receipts = checkout / "session-proofs"

    def sample():
        nonce = secrets.token_hex(10)
        # Keep the same shared inode throughout. Atomic host renames have a
        # separate VirtioFS consistency check and can temporarily hide a name.
        with (checkout / "session-challenge").open("a") as stream:
            stream.write(nonce + "\n")
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            if receipts.exists():
                lines = receipts.read_bytes().split(b"\n")[:-1]
                for line in reversed(lines):
                    token, rows = json.loads(line)
                    if token == nonce:
                        require(len(rows) == 1 and len(rows[0]) == 3 and rows[0][2] == marker,
                                "Live SQL connection lost its committed row")
                        return rows[0][:2]
            time.sleep(0.2)
        raise RuntimeError("Original SQL connection stopped answering fresh challenges")

    return sample


def verify_membership(model, project, run, compose, first, marker, restart_gateway):
    checkout = model.parent
    sample = session_probe(checkout, marker)

    def namespace(cid):
        return run("docker", "exec", cid, "sh", "-ec",
                   "cat /proc/sys/kernel/random/boot_id; readlink /proc/self/ns/net; readlink /proc/self/ns/pid"
                   ).stdout.decode().splitlines()

    def check_loopback_hosts(cid):
        records = {tuple(line.split()) for line in run("docker", "exec", cid, "cat", "/etc/hosts").stdout.decode().splitlines()}
        require(("127.0.0.1", "localhost") in records and ("::1", "localhost", "ip6-localhost", "ip6-loopback") in records,
                "Expected IPv4 and IPv6 loopback records on the member's own root")

    before = sample()
    db = namespace(first["db"])
    app = namespace(first["app"])
    for cid in (first["db"], first["app"]):
        check_loopback_hosts(cid)
    original = model.read_text()
    require(original.count("\nvolumes:\n") == 1, "Expected one top-level volumes section")
    sidecar = """
  observer:
    image: python:3.12-alpine
    network_mode: service:db
    command: ["sleep", "infinity"]
    environment:
      PGHOST: localhost
      PGUSER: developer
      PGDATABASE: workspace
      PGPASSWORD: ${POD_DB_PASSWORD}
"""
    def write_model(extra=""):
        model.write_text(original.replace("\nvolumes:\n", sidecar + extra + "\nvolumes:\n"))

    def check_follower():
        short = compose("ps", "-q", "observer").stdout.decode().strip()
        row, = json.loads(run("docker", "inspect", short).stdout)
        require(row["State"]["Running"] and row["HostConfig"]["NetworkMode"] == "container:" + first["db"],
                "New service did not join the original namespace owner")
        here = namespace(row["Id"])
        check_loopback_hosts(row["Id"])
        require(len(here) == 3 and here[:2] == db[:2] == app[:2] and here[2] not in (app[2], db[2]),
                "New service needs the original VM and network namespace and a separate PID namespace")
        # Pass the pure-Python SQL client through stdin. No bind mount is needed by the new follower.
        library = (checkout.parent / "compose-stack/bootstrap/stackdb.py").read_text()
        result = run("docker", "exec", "-i", row["Id"], "python", "-", payload=(library + """
with connect_postgres() as db:
    import json
    print(json.dumps(db.execute("select value from installed_proof")))
""").encode())
        require(json.loads(result.stdout) == [[marker]], "New service failed authenticated loopback SQL")
        require(sample() == before, "Original PostgreSQL session was replaced during service enrollment")
        return row["Id"]

    first_observer = replacement = second = None

    def change_membership():
        nonlocal first_observer, replacement, second
        (checkout / "unregistered").mkdir()
        write_model("    volumes: [ './unregistered:/new-share:ro' ]\n")
        denied = compose("up", "-d", "observer", check=False, timeout=240)
        require(denied.returncode != 0 and not compose("ps", "-a", "-q", "observer").stdout.strip()
                and sample() == before, "Unregistered bind was accepted or changed the live project")
        write_model()
        compose("up", "-d", "observer", timeout=300)
        first_observer = check_follower()
        compose("up", "-d", "observer", timeout=240)
        require(check_follower() == first_observer, "Repeat up changed the enrolled service")
        write_model("      OBSERVER_REVISION: " + json.dumps(marker) + "\n")
        compose("up", "-d", "observer", timeout=300)
        replacement = check_follower()
        require(replacement != first_observer and run("docker", "exec", replacement, "printenv", "OBSERVER_REVISION"
                ).stdout.decode().strip() == marker and run("docker", "inspect", first_observer, check=False).returncode != 0,
                "Changing the new service's environment failed to replace its original container")
        run("docker", "rm", "-f", replacement)
        require(run("docker", "inspect", replacement, check=False).returncode != 0 and sample() == before,
                "Removing the follower interrupted the original SQL session")
        write_model("    volumes: [ './:/shared-workspace:ro' ]\n")
        compose("up", "-d", "observer", timeout=300)
        second = check_follower()
        require(second not in (first_observer, replacement), "Re-added service reused a retired ID")
        sidecar_reader = """import errno, pathlib, sys
p = pathlib.Path('/shared-workspace/session-challenge')
assert p.read_text() == sys.argv[1]
try:
    p.write_text('unexpected write')
except OSError as error:
    assert error.errno == errno.EROFS, repr(error)
else:
    raise RuntimeError('Read-only inherited workspace accepted a write')
"""
        challenge = (checkout / "session-challenge").read_text()
        run("docker", "exec", "--user", "0", second, "python", "-c", sidecar_reader, challenge)

    try:
        change_membership()
        restart_gateway()
        require(check_follower() == second, "Gateway restart replaced the enrolled service")
        run("docker", "rm", "-f", second)
        require(sample() == before and namespace(first["db"]) == db and namespace(first["app"]) == app,
                "Changing membership replaced an original service")
    finally:
        try:
            pending = compose("ps", "-a", "-q", "observer", check=False)
            for cid in (pending.stdout.decode().splitlines() if pending.returncode == 0 else []):
                row, = json.loads(run("docker", "inspect", cid).stdout)
                labels = row["Config"]["Labels"]
                require(labels["com.docker.compose.service"] == "observer" and labels["com.docker.compose.project"] == project,
                        "Refusing to remove a different service")
                run("docker", "rm", "-f", row["Id"])
        finally:
            model.write_text(original)
    return {"added_follower_ids": [first_observer, replacement, second],
            "same_live_sql_session": True, "inherited_read_only_bind": True,
            "gateway_restart_preserved_added_follower": True}

"""Run the pinned upstream Plausible CE stack on a private stock DockAir gateway.

Check out plausible/community-edition at ec6c4da776547516d8f48159ce1a704df4f475ad,
cache its three linux/arm64 images, then pass --source CHECKOUT --client docker|dockair.
"""

import argparse
from contextlib import closing
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "runtime/pod"))
from verification_gateway import require, serve

COMMIT = "ec6c4da776547516d8f48159ce1a704df4f475ad"
FILES = {
    "compose.yml": "f16fddbef452a41ef2ae435a40f8107d8eec73ca0a31138a80ba2ce7674f2ca7",
    "clickhouse/default-profile-low-resources-overrides.xml": "5d4b3297f73a757ee273bf9ea45cefd039baf2b3f29e6bf6bd7520002f9286d4",
    "clickhouse/ipv4-only.xml": "8fba0c4d96c8cef933b33ec80017e3024f19e1534a4cc5a2f91a69a81ae8fc12",
    "clickhouse/logs.xml": "8f1e01eee64c62fbe6565d3f0a2d2cd1c2755b2f18ebc64f44af6bf47a4a1c56",
    "clickhouse/low-resources.xml": "7c4e4105a0d76661a97bdcbe768d199b96706a88812ef5e37bb95ed8626c435c",
}
IMAGES = {"plausible": "ghcr.io/plausible/community-edition:v3.2.1",
          "plausible_db": "postgres:16-alpine", "plausible_events_db": "clickhouse/clickhouse-server:24.12-alpine"}
VOLUMES = {"db-data", "event-data", "event-logs", "plausible-data"}
HEALTH = {"postgres": "ok", "clickhouse": "ok", "sites_cache": "ok", "sessions": "ok"}


def prepare(checkout, source):
    for name, digest in FILES.items():
        data = (source / name).read_bytes()
        require(hashlib.sha256(data).hexdigest() == digest, f"{name} differs from upstream {COMMIT}")
        target = checkout / name
        target.parent.mkdir(exist_ok=True, parents=True)
        target.write_bytes(data)
        target.chmod(0o644)  # The upstream XML binds are read by ClickHouse's guest user.
    services = {name: {"pull_policy": "never"} for name in IMAGES}
    services["plausible"]["ports"] = ["127.0.0.1::8000"]
    (checkout / "override.json").write_text(json.dumps({
        "services": services, "volumes": {"event-logs": {"driver_opts": {"type": "ext4"}}},
    }))


def request(port, path, event=None):
    headers = {"Accept": "application/json"}
    body = None
    if event is not None:
        body = json.dumps(event)
        headers.update({"Content-Type": "application/json", "User-Agent":
                        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/130.0.0.0 Safari/537.36"})
    with closing(http.client.HTTPConnection("127.0.0.1", port, timeout=8)) as conn:
        conn.request("POST" if body else "GET", path, body=body, headers=headers)
        response = conn.getresponse()
        return response.status, response.getheader("x-plausible-dropped"), response.read(16384)


def wait_ready(port):
    deadline = time.monotonic() + 180
    detail = "no response"
    while time.monotonic() < deadline:
        try:
            status, _, body = request(port, "/api/system/health/ready")
            detail = f"HTTP {status}"
            if status == 200 and json.loads(body) == HEALTH:
                return
        except (OSError, http.client.HTTPException, ValueError) as error:
            detail = type(error).__name__
        time.sleep(1)
    raise RuntimeError("Plausible readiness did not report healthy databases, sites cache and sessions: " + detail)


def verify(work, binary, source, client):
    checkout = work / "upstream"
    prepare(checkout, source)
    plugin = shutil.which("docker-compose")
    require(plugin, "The Docker Compose plugin is required")
    config = work / "client"
    (config / "cli-plugins").mkdir(parents=True)
    (config / "cli-plugins/docker-compose").symlink_to(plugin)
    (config / "config.json").write_text('{"auths":{"dockair.invalid":{}}}')
    project = "plqual-" + secrets.token_hex(5)
    domain = project + ".example.test"
    path = "/qualification-" + secrets.token_hex(8)
    secret = secrets.token_hex(48)
    env = {k: os.environ[k] for k in ("HOME", "PATH", "USER", "LOGNAME", "TMPDIR", "LANG") if k in os.environ}
    env.update(DOCKER_CONFIG=str(config), DOCKER_HOST="unix://" + str(work / "docker.sock"),
               DOCKAIR_HOME=str(work / "state"), DOCKAIR_SOCKET=str(work / "docker.sock"),
               DOCKAIR_DEFAULT_NETWORK_ANCHOR="0",
               BASE_URL="http://127.0.0.1:8000", SECRET_KEY_BASE=secret)
    prefix = "com.dockair.compose." if client == "dockair" else "com.docker.compose."
    project_filter = ["--filter", "label=" + prefix + "project=" + project]

    def run(*args, timeout=90):
        result = subprocess.run(args, cwd=checkout, env=env, capture_output=True, text=True,
                                stdin=subprocess.DEVNULL, timeout=timeout)
        if result.returncode:
            raise RuntimeError(f"{Path(args[0]).name} {args[1]} failed: " +
                               result.stderr.replace(secret, "[redacted]")[-1600:])
        return result.stdout.strip()

    def docker(*args):
        return run("docker", *args)

    def compose(*args):
        return run(binary if client == "dockair" else "docker", "compose", "-p", project,
                   "-f", "compose.yml", "-f", "override.json", *args, timeout=420)

    def selected(*args):
        return set(docker(*args, *project_filter).split())

    def start():
        compose("up", "-d", "--wait", "--wait-timeout", "240")
        ids = {}
        for cid in selected("ps", "-aq", "--no-trunc"):
            row, = json.loads(docker("inspect", cid))
            name = row["Config"]["Labels"][prefix + "service"]
            require(row["Id"] == cid and name not in ids and row["State"]["Running"], "Unexpected service " + name)
            if name != "plausible":
                require(row["State"]["Health"]["Status"] == "healthy", name + " is unhealthy")
            ids[name] = cid
        require(ids.keys() == IMAGES.keys(), "Expected all three upstream services")
        for name, limit in (("plausible", 65535), ("plausible_events_db", 262144)):
            limits = docker("exec", ids[name], "cat", "/proc/1/limits")
            match = re.search(r"^Max open files\s+(\d+)\s+(\d+)\s+files\s*$", limits, re.MULTILINE)
            require(match and match.groups() == (str(limit), str(limit)),
                    f"{name} PID 1 did not inherit the upstream soft and hard nofile limit of {limit}")
        host, port = docker("port", ids["plausible"], "8000/tcp").rsplit(":", 1)
        require(host == "127.0.0.1", "Expected a single loopback HTTP publication")
        wait_ready(int(port))
        ch = ids["plausible_events_db"]
        owner = docker("exec", ch, "id", "-u", "clickhouse")
        require(owner.isdecimal() and owner != "0" and
                docker("exec", ch, "stat", "-c", "%u", "/var/log/clickhouse-server") == owner,
                "ClickHouse does not own its log mount")
        require(docker("exec", ch, "stat", "-f", "-c", "%t", "/var/log/clickhouse-server") == "ef53",
                "ClickHouse logs are not on a Linux ext filesystem")
        return ids, int(port)

    def pg(ids, sql):
        return docker("exec", ids["plausible_db"], "psql", "-XqAt", "-v", "ON_ERROR_STOP=1",
                      "-U", "postgres", "-d", "plausible_db", "-c", sql)

    def assert_event(ids, site_id):
        query = (f"SELECT count() FROM plausible_events_db.events_v2 WHERE site_id={site_id} "
                 f"AND name='pageview' AND hostname='{domain}' AND pathname='{path}'")
        deadline = time.monotonic() + 90
        while True:
            count = docker("exec", ids["plausible_events_db"], "clickhouse-client", "--query", query)
            if count == "1":
                return
            require(count == "0" and time.monotonic() < deadline, "Expected one stored Plausible pageview, got " + count)
            time.sleep(1)

    with serve(work, env, binary):
        for image in IMAGES.values():
            require(docker("image", "inspect", "--format", "{{.Os}}/{{.Architecture}}", image) == "linux/arm64",
                    "Expected cached linux/arm64 " + image)
        require(not any(selected(*args) for args in (("ps", "-aq"), ("network", "ls", "-q"), ("volume", "ls", "-q"))),
                "Expected a fresh private project")
        try:
            first, port = start()
            # The fixture creates a real tracked site in Plausible's migrated schema.
            site_id = pg(first, f"""
                WITH team AS (INSERT INTO teams (name, inserted_at, updated_at)
                              VALUES ('{project}', now(), now()) RETURNING id)
                INSERT INTO sites (domain, team_id, timezone, inserted_at, updated_at)
                SELECT '{domain}', id, 'Etc/UTC', now(), now() FROM team RETURNING id""")
            require(site_id.isdecimal(), "Expected a new PostgreSQL site ID")
            event = {"name": "pageview", "url": "https://" + domain + path, "domain": domain}
            deadline = time.monotonic() + 120
            while True:
                status, dropped, body = request(port, "/api/event", event)
                require(status == 202 and body == b"ok", f"Plausible rejected the pageview with HTTP {status}")
                if dropped is None:
                    break
                # A newly inserted site may not have reached Plausible's site cache yet.
                require(dropped == "1" and time.monotonic() < deadline, "Plausible kept dropping the pageview")
                time.sleep(2)
            assert_event(first, site_id)
            volumes = {project + "_" + name for name in VOLUMES}
            require(selected("volume", "ls", "-q") == volumes, "Expected four owned named volumes")
            compose("down")
            require(not selected("ps", "-aq") and not selected("network", "ls", "-q") and
                    selected("volume", "ls", "-q") == volumes, "down did not preserve just the named volumes")
            second, _ = start()
            require(set(first.values()).isdisjoint(second.values()), "Expected fresh containers for every service")
            require(pg(second, f"SELECT id FROM sites WHERE domain='{domain}'") == site_id,
                    "Fresh PostgreSQL container lost the tracked site")
            assert_event(second, site_id)
        except Exception:
            # Save startup diagnostics before removing the workload, including guest stderr.
            for cid in selected("ps", "-aq", "--no-trunc"):
                name = docker("inspect", "--format", "{{.Name}}", cid).lstrip("/")
                log = subprocess.run(["docker", "logs", "--tail", "100", cid], env=env, capture_output=True,
                                     text=True, errors="replace", timeout=20)
                (work / (name + ".log")).write_text((log.stdout + log.stderr).replace(secret, "[redacted]"))
            raise
        finally:
            compose("down", "--volumes", "--remove-orphans")
            for args in (("ps", "-aq"), ("network", "ls", "-q"), ("volume", "ls", "-q")):
                require(not selected(*args), "Teardown retained project resources: " + args[0])
    return {"client": client, "commit": COMMIT, "fresh_generations": 2, "http_ready": HEALTH,
            "clickhouse_log_owner_verified": True, "pid1_nofile": {"plausible": 65535, "plausible_events_db": 262144},
            "postgresql_site_retained": True,
            "clickhouse_pageviews_retained": 1, "cleanup": True}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, required=True)
    parser.add_argument("--client", choices=["dockair", "docker"], required=True)
    parser.add_argument("--dockair", type=Path, default=ROOT / "bin/dockair")
    args = parser.parse_args()
    os.umask(0o077)
    work = Path(tempfile.mkdtemp(prefix="da-plaus-", dir="/private/tmp"))
    try:
        result = verify(work, args.dockair.resolve(strict=True), args.source, args.client)
    except BaseException:
        print("Private verification diagnostics retained in", work, file=sys.stderr)
        raise
    shutil.rmtree(work)
    print(json.dumps(result))

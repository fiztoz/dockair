"""Verify Authentik 2026.8.5 on a private gateway using cached ARM64 images."""
import argparse
from contextlib import closing
import hashlib
import http.client
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "runtime/pod"))
from verification_gateway import require, serve

COMPOSE_SHA256 = "a3e138b5a85844d15c4a7ba6339997e43c0479d9d198582c67dd19523aadc694"
IMAGES = ["ghcr.io/goauthentik/server:2026.8.5", "docker.io/library/postgres:16-alpine"]


def verify(work, binary, source, init_image, client):
    upstream = source.read_bytes()
    require(hashlib.sha256(upstream).hexdigest() == COMPOSE_SHA256, "Expected the upstream 2026.8.5 compose.yml")
    project = "akqual-" + secrets.token_hex(4)
    label_prefix = "com.dockair.compose." if client == "dockair" else "com.docker.compose."
    project_filter = "label=" + label_prefix + "project=" + project
    checkout = work / "checkout"
    checkout.mkdir()
    (checkout / "compose.yml").write_bytes(upstream)
    db_password = secrets.token_hex(24)
    secret_key = secrets.token_hex(48)
    (checkout / ".env").write_text(
        f"PG_PASS={db_password}\nAUTHENTIK_SECRET_KEY={secret_key}\n"
        "COMPOSE_PORT_HTTP=127.0.0.1:0\nCOMPOSE_PORT_HTTPS=127.0.0.1:0\n")
    # The official worker talks to Docker. Give it this test's isolated gateway even
    # on a Mac where /var/run/docker.sock belongs to another running daemon.
    override = {"services": {"worker": {"volumes": [f"{work}/docker.sock:/var/run/docker.sock"]}}}
    (checkout / "private-socket.json").write_text(json.dumps(override))
    plugins = work / "docker-config/cli-plugins"
    plugins.mkdir(parents=True)
    plugin = shutil.which("docker-compose")
    require(plugin, "The Docker Compose plugin is required")
    plugins.joinpath("docker-compose").symlink_to(plugin)
    (plugins.parent / "config.json").write_text('{"auths":{"dockair.invalid":{}}}')
    env = {k: os.environ[k] for k in ["HOME", "PATH", "USER", "LOGNAME", "TMPDIR", "LANG"] if k in os.environ}
    env.update(DOCKER_HOST="unix://" + str(work / "docker.sock"), DOCKER_CONFIG=str(plugins.parent),
               DOCKAIR_SOCKET=str(work / "docker.sock"), DOCKAIR_HOME=str(work / "state"),
               DOCKAIR_INIT_IMAGE=init_image, DOCKAIR_DEFAULT_NETWORK_ANCHOR="0")

    def run(*args, timeout=120):
        result = subprocess.run(args, cwd=checkout, env=env, capture_output=True, timeout=timeout,
                                stdin=subprocess.DEVNULL)
        if result.returncode:
            error = result.stderr.decode(errors="replace").replace(db_password, "[redacted]").replace(secret_key, "[redacted]")
            raise RuntimeError(f"{Path(args[0]).name} {args[1]} failed: {error[-1500:]}")
        return result.stdout.decode().strip()

    def docker(*args):
        return run("docker", *args)

    def compose(*args):
        return run(binary if client == "dockair" else "docker", "compose", "-p", project,
                   "-f", "compose.yml", "-f", "private-socket.json", *args, timeout=360)

    def selected():
        return docker("ps", "-aq", "--no-trunc", "--filter", project_filter).split()

    def start():
        compose("up", "-d", "--wait", "--wait-timeout", "240")
        ids = {}
        for cid in selected():
            row, = json.loads(docker("inspect", cid))
            labels = row["Config"]["Labels"]
            name = labels[label_prefix + "service"]
            require(labels[label_prefix + "project"] == project and row["Id"] == cid and name not in ids and
                    row["State"]["Running"] and row["State"]["Health"]["Status"] == "healthy",
                    "Unexpected service identity or health for " + name)
            ids[name] = cid
        require(set(ids) == {"postgresql", "server", "worker"}, "Expected three healthy upstream services")
        endpoint = docker("port", ids["server"], "9000/tcp")
        host, port = endpoint.rsplit(":", 1)
        require(host == "127.0.0.1", "Unexpected public HTTP address")
        with closing(http.client.HTTPConnection(host, int(port), timeout=10)) as connection:
            connection.request("GET", "/-/health/ready/")
            require(connection.getresponse().status == 200, "Authentik readiness endpoint failed")
        return ids

    def guest(cid, *args):
        return docker("exec", "--user", "authentik", cid, *args)

    token = secrets.token_hex(12)
    with serve(work, env, binary):
        for image in [init_image, *IMAGES]:
            docker("image", "inspect", "--format", "{{.Id}}", image)
        require(not selected(), "Test project already exists")
        try:
            first = start()
            uid = guest(first["worker"], "id", "-u")
            require(uid.isdecimal() and uid != "0", "Expected the non-root Authentik user")
            for svc, path in [("worker", "/data"), ("worker", "/certs"), ("server", "/data")]:
                require(guest(first[svc], "stat", "-c", "%u", path) == uid, "Incorrect Linux owner on " + path)
            guest(first["worker"], "sh", "-ec", 'umask 077; printf "%s" "$1" > /data/ownership-proof', "sh", token)
            host_file = checkout / "data/ownership-proof"
            require(host_file.read_text() == token, "Worker write did not reach the Mac")
            # Stock VirtioFS can cache directory entries separately in each VM.
            deadline = time.monotonic() + 8
            while True:
                try:
                    if guest(first["server"], "cat", "/data/ownership-proof") == token:
                        break
                except RuntimeError:
                    pass
                require(time.monotonic() < deadline, "Second service could not read the worker's private file")
                time.sleep(0.2)
            compose("down")
            require(not selected(), "Containers survived down")
            host_file.write_text("host-" + token)
            second = start()
            require(set(second.values()).isdisjoint(first.values()), "Expected fresh service containers")
            require(guest(second["server"], "cat", "/data/ownership-proof") == "host-" + token,
                    "Fresh server did not see the host edit")
            require(guest(second["worker"], "stat", "-c", "%u:%a", "/data/ownership-proof") == uid + ":600",
                    "Linux owner or mode did not persist across fresh workers")
            require(host_file.stat().st_uid == os.getuid(), "Host file is no longer owned by its Mac user")
        finally:
            compose("down", "--volumes", "--remove-orphans")
            require(not selected(), "Private project retained containers")
            for resource in ("network", "volume"):
                require(not docker(resource, "ls", "-q", "--filter", project_filter),
                        "Private project retained " + resource)
    return {"client": client, "healthy_services": sorted(second), "fresh_generations": 2,
            "http_ready": True, "linux_owner": uid, "host_file_round_trip": True, "cleanup": True}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compose-file", required=True, type=Path)
    parser.add_argument("--init-image", required=True, help="loaded ownership-aware guest image")
    parser.add_argument("--dockair", type=Path, default=ROOT / "bin/dockair")
    parser.add_argument("--client", choices=["dockair", "docker"], default="dockair")
    args = parser.parse_args()
    os.umask(0o077)
    work = Path(tempfile.mkdtemp(prefix="da-authentik-", dir="/private/tmp"))
    try:
        result = verify(work, args.dockair.resolve(strict=True), args.compose_file, args.init_image, args.client)
    except BaseException:
        print("Private verification diagnostics retained in", work, file=sys.stderr)
        raise
    shutil.rmtree(work)
    print(json.dumps(result))

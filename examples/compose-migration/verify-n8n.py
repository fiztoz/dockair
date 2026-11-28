"""Verify the pinned n8n PostgreSQL example on a private stock DockAir gateway.

Pass the upstream docker-compose/withPostgres directory to --source. Cache the
three linux/arm64 images first. Use --registry docker-hub to explicitly select
the mirror when the upstream registry is unavailable.
"""
import argparse
from contextlib import closing
import hashlib
import http.client
from http.cookies import SimpleCookie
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
import uuid

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "runtime/pod"))
from verification_gateway import require, serve

COMMIT = "1f1d7452db790fdec1e6e8e941d4f01f4341e4bd"
FILES = {
    ".env": "244043b0179831cc03b9987eec6091cdb31b24d35fc795b1d4669b59ad1a9c87",
    "docker-compose.yml": "448775fd1b5cce2de5b224749aabe6a18003a39ec30b2323d9c54ab79d7e5398",
    "init-data.sh": "e5100cf5b8c394f4d5ed672bbe015469fd0fa692ca15a248b0b568a81156e0be",
}
N8N_IMAGES = {"upstream": "docker.n8n.io/n8nio/n8n:2.47.4", "docker-hub": "docker.io/n8nio/n8n:2.47.4"}
# DockAir reports the root descriptor as the image ID. A linux/arm64-only
# import may retain the child manifest as its root instead of the full index.
N8N_DIGESTS = {
    "sha256:56a3f0d56c2888b53ca7d89de4aa3de702888f33667c96a1f1d7118548f979e9",
    "sha256:dde92482b17091ee31b5076073c4e868be5286ab124f5348b9a2b2ef9d771d39",
}


def prepare(work, source, registry):
    for name, digest in FILES.items():
        data = (source / name).read_bytes()
        require(hashlib.sha256(data).hexdigest() == digest, f"{name} differs from upstream {COMMIT}")
        target = work / name
        target.write_bytes(data)
        if name == "init-data.sh":
            target.chmod(0o755)  # PostgreSQL executes the upstream guest bind as its database user.
    image = "    image: " + N8N_IMAGES[registry] + "\n" if registry == "docker-hub" else ""
    (work / "override.yaml").write_text(
        "services:\n"
        "  postgres:\n"
        "    pull_policy: never\n"
        "  n8n-runner:\n"
        "    pull_policy: never\n"
        "  n8n:\n" + image +
        "    pull_policy: never\n"
        "    ports: !override ['127.0.0.1::5678']\n"
        "    environment:\n"
        "      N8N_DIAGNOSTICS_ENABLED: 'false'\n"
        "      N8N_VERSION_NOTIFICATIONS_ENABLED: 'false'\n"
        "      N8N_TEMPLATES_ENABLED: 'false'\n"
    )


def request(port, path, payload=None, cookie="", browser_id="", timeout=30):
    headers = {"Accept": "application/json", "Content-Type": "application/json"}
    if cookie:
        headers["Cookie"] = cookie
    if browser_id:
        headers["browser-id"] = browser_id
    body = json.dumps(payload) if payload is not None else None
    with closing(http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)) as conn:
        conn.request("POST" if body is not None else "GET", path, body, headers)
        response = conn.getresponse()
        return response.status, response.getheaders(), response.read(1 << 20)


def wait_ready(port):
    deadline = time.monotonic() + 240
    detail = "no response"
    while time.monotonic() < deadline:
        try:
            status, _, body = request(port, "/healthz/readiness", timeout=5)
            detail = f"HTTP {status}"
            if status == 200 and json.loads(body).get("status") == "ok":
                return
        except (OSError, http.client.HTTPException, ValueError) as error:
            detail = type(error).__name__
        time.sleep(1)
    raise RuntimeError("n8n did not report a ready, migrated database: " + detail)


def workflow(name):
    return {
        "name": name, "nodes": [
            {"id": str(uuid.uuid4()), "webhookId": str(uuid.uuid4()), "name": "Webhook",
             "type": "n8n-nodes-base.webhook", "typeVersion": 2, "position": [0, 0],
             "parameters": {"httpMethod": "POST", "path": name, "responseMode": "lastNode",
                            "responseData": "firstEntryJson", "options": {}}},
            {"id": str(uuid.uuid4()), "name": "Transform", "type": "n8n-nodes-base.code",
             "typeVersion": 2, "position": [260, 0],
             "parameters": {"jsCode": "const text = $input.first().json.body.challenge;\n"
                                      "return [{json: {answer: text.split('').reverse().join('')}}];"}},
        ], "connections": {"Webhook": {"main": [[{"node": "Transform", "type": "main", "index": 0}]]}},
        "settings": {"executionOrder": "v1"},
    }


def execute_webhook(port, name):
    challenge = secrets.token_hex(18)
    # Publishing and startup may briefly precede production webhook registration.
    deadline = time.monotonic() + 90
    while True:
        status, _, body = request(port, "/webhook/" + name, {"challenge": challenge}, timeout=90)
        if status != 404 or time.monotonic() >= deadline:
            break
        time.sleep(1)
    require(status == 200 and json.loads(body) == {"answer": challenge[::-1]},
            f"The external JavaScript runner did not answer the webhook challenge (HTTP {status})")


def verify(work, binary, source, client, registry):
    prepare(work, source, registry)
    plugins = work / "client/cli-plugins"
    plugins.mkdir(parents=True)
    plugin = shutil.which("docker-compose")
    require(plugin, "Install the Docker Compose plugin before running this verifier")
    (plugins / "docker-compose").symlink_to(Path(plugin).resolve(strict=True))
    (plugins.parent / "config.json").write_text('{"auths":{"dockair.invalid":{}}}')
    env = {k: os.environ[k] for k in ("HOME", "PATH", "USER", "LOGNAME", "TMPDIR", "LANG") if k in os.environ}
    env.update(DOCKER_CONFIG=str(plugins.parent), DOCKER_HOST="unix://" + str(work / "docker.sock"),
               DOCKAIR_HOME=str(work / "state"), DOCKAIR_SOCKET=str(work / "docker.sock"),
               DOCKAIR_DEFAULT_NETWORK_ANCHOR="0", POSTGRES_USER="qual_admin", POSTGRES_NON_ROOT_USER="qual_app",
               POSTGRES_PASSWORD=secrets.token_hex(24), POSTGRES_NON_ROOT_PASSWORD=secrets.token_hex(24),
               RUNNERS_AUTH_TOKEN=secrets.token_hex(32))
    project = "n8nqual-" + secrets.token_hex(5)
    prefix = "com.dockair.compose." if client == "dockair" else "com.docker.compose."
    labels = ["--filter", "label=" + prefix + "project=" + project]
    images = {"n8n": N8N_IMAGES[registry], "postgres": "postgres:18", "n8n-runner": "n8nio/runners:2.47.4"}
    volumes = {project + "_db_storage", project + "_n8n_storage"}
    anonymous = set()
    browser_id = str(uuid.uuid4())
    cookie = ""
    password = "Ae9!" + secrets.token_hex(24)
    protected = [env[key] for key in ("POSTGRES_PASSWORD", "POSTGRES_NON_ROOT_PASSWORD", "RUNNERS_AUTH_TOKEN")]
    protected.append(password)

    def redact(text):
        for value in protected:
            text = text.replace(value, "[redacted]")
        return text

    def run(*args, timeout=90):
        result = subprocess.run(args, cwd=work, env=env, capture_output=True, text=True, errors="replace",
                                stdin=subprocess.DEVNULL, timeout=timeout)
        if result.returncode:
            raise RuntimeError(f"{Path(args[0]).name} {args[1]} failed: " + redact(result.stderr)[-1500:])
        return result.stdout.strip()

    def docker(*args):
        return run("docker", *args)

    files = ["-p", project, "-f", "docker-compose.yml", "-f", "override.yaml"]

    def compose(*args):
        return run(binary if client == "dockair" else "docker", "compose", *files, *args, timeout=420)

    def selected(*args):
        return set(docker(*args, *labels).split())

    def services():
        ids = selected("ps", "-aq", "--no-trunc")
        rows = json.loads(docker("inspect", *sorted(ids))) if ids else []
        result = {}
        for row in rows:
            name = row["Config"]["Labels"][prefix + "service"]
            require(row["Id"] in ids and name in images and name not in result, "Unexpected project container")
            result[name] = row
            # Plain down leaves the postgres:18 image's anonymous parent volume on some clients.
            if name == "postgres":
                for mount in row["Mounts"]:
                    if mount["Type"] == "volume" and mount["Destination"] == "/var/lib/postgresql":
                        anonymous.add(mount["Name"])
        return result

    def check_dns(app, runner, pg_address):
        require(pg_address, "PostgreSQL has no address on the project network")
        lookup = ("const {lookup} = require('node:dns').promises;"
                  "Promise.all(['postgres','postgres-1'].map(host => lookup(host,{family:4})"
                  ".then(r => r.address).catch(err => err.code)))"
                  ".then(results => console.log(JSON.stringify(results)));")
        deadline = time.monotonic() + 60
        detail = "no reply"
        while time.monotonic() < deadline:
            try:
                answers = []
                for cid, node in ((app, "node"), (runner, "/usr/local/bin/node")):
                    remaining = max(0.1, deadline - time.monotonic())
                    answers.append(json.loads(run("docker", "exec", cid, node, "-e", lookup, timeout=min(remaining, 15))))
                if answers == [[pg_address, pg_address], [pg_address, "ENOTFOUND"]]:
                    return
                detail = str(answers)
            except subprocess.TimeoutExpired:
                detail = "DNS lookup timed out"
            time.sleep(1)
        raise RuntimeError("Expected postgres-1 only in n8n's view, and postgres in both. Got " + detail)

    def start():
        compose("up", "-d", "--wait", "--wait-timeout", "240")
        rows = services()
        require(rows.keys() == images.keys() and all(row["State"]["Running"] for row in rows.values()),
                "Expected three running upstream services")
        postgres = rows["postgres"]
        app = rows["n8n"]
        require(postgres["State"]["Health"]["Status"] == "healthy" and
                postgres["State"]["StartedAt"] <= app["State"]["StartedAt"], "PostgreSQL did not start first and healthy")
        network = project + "_default"
        pg_address = postgres["NetworkSettings"]["Networks"][network]["IPAddress"]
        check_dns(app["Id"], rows["n8n-runner"]["Id"], pg_address)
        host, port = docker("port", app["Id"], "5678/tcp").rsplit(":", 1)
        require(host == "127.0.0.1", "Expected exactly one loopback n8n HTTP publication")
        wait_ready(int(port))
        require(selected("volume", "ls", "-q") == volumes, "Expected both project-owned named volumes")
        return {name: row["Id"] for name, row in rows.items()}, int(port)

    def rest(port, path, payload=None):
        status, headers, body = request(port, "/rest/" + path, payload, cookie, browser_id)
        require(status in (200, 201), f"n8n {path} returned HTTP {status}: " + redact(body.decode(errors="replace"))[:350])
        return headers, json.loads(body)["data"]

    def encryption_key_hash(cid):
        script = ("const fs = require('node:fs'); const crypto = require('node:crypto');"
                  "const path = '/home/node/.n8n/config'; const stat = fs.statSync(path);"
                  "if (process.getuid() !== 1000 || stat.uid !== process.getuid() || (stat.mode & 0o777) !== 0o600)"
                  " throw new Error('n8n settings must be private to the node user');"
                  "const {encryptionKey} = JSON.parse(fs.readFileSync(path));"
                  "if (!encryptionKey) process.exit(1);"
                  "console.log(crypto.createHash('sha256').update(encryptionKey).digest('hex'));")
        digest = docker("exec", cid, "node", "-e", script)
        require(re.fullmatch("[a-f0-9]{64}", digest), "Missing generated n8n encryption key")
        return digest

    # Check the actual merge before either client can publish the project's upstream wildcard port.
    model = json.loads(run("docker", "compose", *files, "config", "--format", "json"))
    publications = [(name, port) for name, service in model["services"].items() for port in service.get("ports", [])]
    require(len(publications) == 1 and publications[0][0] == "n8n", "Unexpected published services")
    port = publications[0][1]
    require(port["host_ip"] == "127.0.0.1" and port["target"] == 5678 and not port.get("published"),
            "Expected only an ephemeral loopback port")

    with serve(work, env, binary):
        image_ids = {}
        for name, ref in images.items():
            row, = json.loads(docker("image", "inspect", ref))
            require(row["Os"] == "linux" and row["Architecture"] == "arm64", "Expected cached linux/arm64 " + ref)
            image_ids[name] = row["Id"]
        require(image_ids["n8n"] in N8N_DIGESTS, "n8n does not match the pinned ARM64 manifest or index")
        before_volumes = set(docker("volume", "ls", "-q").split())
        require(not any(selected(*cmd) for cmd in (("ps", "-aq"), ("network", "ls", "-q"), ("volume", "ls", "-q"))),
                "Expected a fresh private project")
        try:
            first, port = start()
            key_hash = encryption_key_hash(first["n8n"])
            headers, _ = rest(port, "owner/setup", {"email": project + "@example.test", "password": password,
                                                    "firstName": "DockAir", "lastName": "Verification"})
            cookies = SimpleCookie()
            for key, value in headers:
                if key.lower() == "set-cookie":
                    cookies.load(value)
            require("n8n-auth" in cookies, "n8n did not create a private owner session")
            cookie = "n8n-auth=" + cookies["n8n-auth"].value
            protected.append(cookies["n8n-auth"].value)
            _, saved = rest(port, "workflows", workflow(project))
            path = "workflows/" + saved["id"]
            _, published = rest(port, path + "/activate", {"versionId": saved["versionId"]})
            require(published["activeVersionId"] == saved["versionId"], "n8n did not publish the saved workflow")
            execute_webhook(port, project)

            compose("down")
            require(not selected("ps", "-aq") and not selected("network", "ls", "-q") and
                    selected("volume", "ls", "-q") == volumes, "down did not preserve the two named volumes")
            second, port = start()
            require(set(first.values()).isdisjoint(second.values()), "Expected three fresh containers")
            require(encryption_key_hash(second["n8n"]) == key_hash, "n8n lost its generated encryption key")
            _, restored = rest(port, path)
            require(restored["id"] == saved["id"] and restored["name"] == project and
                    restored["activeVersionId"] == saved["versionId"], "n8n lost its published workflow")
            execute_webhook(port, project)
        except BaseException:
            try:
                for name, row in services().items():
                    result = subprocess.run(["docker", "logs", "--tail", "100", row["Id"]], env=env, capture_output=True,
                                            text=True, errors="replace", timeout=20)
                    (work / (name + ".log")).write_text(redact(result.stdout + result.stderr))
            except Exception as error:
                print("Could not capture container diagnostics:", redact(str(error)), file=sys.stderr)
            raise
        finally:
            original_error = sys.exc_info()[1]
            try:
                compose("down", "--volumes", "--remove-orphans")
                remaining = set(docker("volume", "ls", "-q").split())
                for volume in sorted((remaining - before_volumes) & anonymous):
                    row, = json.loads(docker("volume", "inspect", volume))
                    require(row["Name"] == volume and "com.docker.volume.anonymous" in (row.get("Labels") or {}),
                            "Refusing to remove an unmarked PostgreSQL parent volume")
                    docker("volume", "rm", volume)
                require(set(docker("volume", "ls", "-q").split()) == before_volumes and
                        not selected("ps", "-aq") and not selected("network", "ls", "-q"), "Teardown retained resources")
            except Exception as error:
                if original_error is None:
                    raise
                print("Additional teardown failure:", redact(str(error)), file=sys.stderr)
    return {"client": client, "commit": COMMIT, "n8n_image": images["n8n"], "image_ids": image_ids,
            "fresh_generations": 2, "readiness": True, "postgres_dns": True, "private_postgres_link": True,
            "owner_session_retained": True,
            "published_workflow_retained": True, "encryption_key_retained": True, "config_uid": 1000, "config_mode": "0600",
            "external_javascript_webhooks": 2, "cleanup": True}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, required=True)
    parser.add_argument("--client", choices=("docker", "dockair"), required=True)
    parser.add_argument("--registry", choices=N8N_IMAGES, default="upstream")
    parser.add_argument("--dockair", type=Path, default=ROOT / "bin/dockair")
    args = parser.parse_args()
    os.umask(0o077)
    work = Path(tempfile.mkdtemp(prefix="da-n8n-", dir="/private/tmp"))
    try:
        evidence = verify(work, args.dockair.resolve(strict=True), args.source, args.client, args.registry)
    except BaseException:
        print("Private verification diagnostics retained in", work, file=sys.stderr)
        raise
    shutil.rmtree(work)
    print(json.dumps(evidence))

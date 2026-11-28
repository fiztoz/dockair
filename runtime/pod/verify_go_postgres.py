"""Open the official Go & PostgreSQL Dev Container and compile a client inside it.

Requires a signed DockAir with pod assets, an ARM64 postgres:latest already
present, the Dev Containers CLI, Docker Compose/buildx and the Go toolchain.
The first build may download the official Go base into the native/builder caches.
"""
import argparse
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile
import time

from verification_gateway import require, run, serve
from verify import cached_manifest

ROOT = Path(__file__).resolve().parents[2]
REVISION = "21724ab04e0d7c580070c693f707105e33fc246c"
CLI = ROOT / "examples/devcontainers/node_modules/@devcontainers/cli/devcontainer.js"
STORE = Path.home() / "Library/Application Support/com.apple.container"
GO_BASE = "mcr.microsoft.com/devcontainers/go:2-1.27-trixie"
COMPOSE = ".devcontainer/docker-compose.yml"
CONFIG = ".devcontainer/devcontainer.json"


def prepare_workspace(work, template):
    project = work / "shared/project"
    project.mkdir(parents=True)
    source = "src/go-postgres/"
    files = subprocess.check_output(["git", "-C", template, "ls-tree", "-r", "--name-only",
                                     REVISION, source], text=True).splitlines()
    require(files and all(name.startswith(source) for name in files), "Missing pinned Go template")
    for name in files:
        target = project / name.removeprefix(source)
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(subprocess.check_output(["git", "-C", template, "show", REVISION + ":" + name]))
    metadata = json.loads((project / "devcontainer-template.json").read_bytes())
    option = metadata["options"]["imageVariant"]["default"]
    require(metadata["id"] == "go-postgres" and option == "1.27-trixie", "Unexpected Go template default")
    dockerfile = project / ".devcontainer/Dockerfile"
    data = dockerfile.read_bytes()
    token = b"${templateOption:imageVariant}"
    require(data.count(token) == 1, "Invalid Dockerfile option")
    dockerfile.write_bytes(data.replace(token, option.encode()))
    # Vendor the existing lib/pq acceptance client using its checked-in go.sum.
    # The compiler and the test runner themselves must run inside the opened workspace.
    client = project / "pgquery"
    shutil.copytree(ROOT / "runtime/pod/checks/pgquery", client)
    subprocess.run(["go", "mod", "vendor"], cwd=client, check=True,
                   env=dict(os.environ, GOWORK="off", GOTOOLCHAIN="local"))
    return project


def check_debugger(docker, app, db, host):
    debug_settings = {k: host.get(k) for k in ("Init", "CapAdd", "SecurityOpt")}
    require(host.get("Init") is True and host.get("CapAdd") in (["SYS_PTRACE"], ["CAP_SYS_PTRACE"]) and
            host.get("SecurityOpt") == ["seccomp=unconfined"],
            f"Unexpected debugger options in inspect: {debug_settings}")

    def status(container, path):
        text = docker("exec", "--user", "0", container, "cat", path).stdout.decode()
        return dict(line.split(":\t", 1) for line in text.splitlines() if ":\t" in line)

    # CAP_SYS_PTRACE has bit number 19 in Linux's UAPI.
    ptrace = 1 << 19
    init = status(app, "/proc/1/status")
    root_exec = status(app, "/proc/self/status")
    require(int(init["CapBnd"], 16) & ptrace and init["Seccomp"] == "0",
            "The app init process lacks the debugger capability or runs under a seccomp filter")
    require(all(int(root_exec[cap], 16) & ptrace for cap in ["CapBnd", "CapPrm", "CapEff"]) and
            root_exec["Seccomp"] == "0", "A root exec did not receive the app's debugger settings")
    require(not int(status(db, "/proc/1/status")["CapBnd"], 16) & ptrace,
            "The Go app's ptrace capability leaked into its database")


def verify(work, binary, template, cli, editor):
    workspace = prepare_workspace(work, template)
    files = [workspace / p for p in [CONFIG, COMPOSE, ".devcontainer/.env", ".devcontainer/Dockerfile"]]
    config_hashes = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in files}
    plugins = work / "docker-config/cli-plugins"
    plugins.mkdir(parents=True)
    for name in ("docker-compose", "docker-buildx"):
        executable = shutil.which(name)
        require(executable, "Missing " + name)
        (plugins / name).symlink_to(executable)
    (plugins.parent / "config.json").write_text('{"auths":{"dockair.invalid":{}}}')
    project = "gopg-" + secrets.token_hex(6)
    image = "docker.io/library/" + project + "-app:latest"
    env = {k: os.environ[k] for k in ("PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG") if k in os.environ}
    env.update(DOCKER_CONFIG=str(plugins.parent), DOCKER_HOST="unix://" + str(work / "docker.sock"),
               DOCKAIR_HOME=str(work / "state"), DOCKAIR_ENGINE_POD_PROJECT=project,
               COMPOSE_PROJECT_NAME=project, DOCKAIR_DEFAULT_NETWORK_ANCHOR="0", PYTHONDONTWRITEBYTECODE="1")

    def state():
        return json.loads((STORE / "state.json").read_bytes())

    db_digest, _ = cached_manifest(STORE, state(), "docker.io/library/postgres:latest")

    def docker(*args, **kw):
        return run(["docker", *args], env, **kw)

    def compose(*args, **kw):
        return docker("compose", "-p", project, "-f", workspace / COMPOSE, *args, **kw)

    def dev(action, *args, timeout=180):
        command = ["node", cli, action, "--workspace-folder", workspace,
                   "--user-data-folder", work / "devcontainer-data", *args]
        with (work / "devcontainer.log").open("ab") as log:
            result = subprocess.run(command, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                    stderr=log, timeout=timeout)
        require(result.returncode == 0, f"devcontainer {action} exited {result.returncode}: " +
                result.stdout.decode(errors="replace")[-1000:])
        return result.stdout.decode().strip()

    selector = ["--filter", "label=com.docker.compose.project=" + project]

    def empty():
        return not any(docker(*args, *selector).stdout.strip() for args in
                       [("ps", "-aq"), ("volume", "ls", "-q"), ("network", "ls", "-q")])

    def verify_workspace(app):
        db = compose("ps", "-q", "db").stdout.decode().strip()
        record, = json.loads(docker("inspect", app).stdout)
        database, = json.loads(docker("inspect", db).stdout)
        require(record["Config"]["Labels"].get("com.docker.compose.project") == project and
                record["HostConfig"]["NetworkMode"] == "container:" + db and
                record["Image"] == state()[image]["digest"], "Wrong app image or database namespace")
        require(database["Config"]["Labels"].get("com.docker.compose.project") == project and
                database["Config"]["Labels"].get("com.docker.compose.service") == "db" and
                database["Image"] == state()["docker.io/library/postgres:latest"]["digest"],
                "Database did not use the expected PostgreSQL image")
        check_debugger(docker, app, db, record["HostConfig"])
        marker = secrets.token_hex(16)
        test = workspace / "pgquery/edit_test.go"
        test.write_text('''package main

import (
    "os"
    "testing"
)

func TestWorkspace(t *testing.T) {
    if err := os.WriteFile("guest-save", []byte("MARKER"), 0644); err != nil {
        t.Fatal(err)
    }
}
'''.replace("MARKER", marker))
        version = dev("exec", "sh", "-ec", 'test "$(id -un)" = vscode && test "$(id -u)" != 0 && go version')
        require("go1.27" in version and "linux/arm64" in version, "Unexpected Go version or platform")
        dev("exec", "sh", "-ec", 'cd pgquery && export GOTOOLCHAIN=local GOPROXY=off GOFLAGS="-p=1" && '
            'go test -mod=vendor -v . && go build -mod=vendor -o /tmp/pgquery .', timeout=300)
        require((workspace / "pgquery/guest-save").read_text() == marker, "Go test did not save the host edit")

        def query(statement, *params, diagnostic_loopback=False):
            hostname = "127.0.0.1" if diagnostic_loopback else '"$POSTGRES_HOSTNAME"'
            return json.loads(dev("exec", "sh", "-ec",
                f'export PGHOST={hostname} PGDATABASE="$POSTGRES_DB" PGUSER="$POSTGRES_USER" '
                'PGPASSWORD="$POSTGRES_PASSWORD"; exec /tmp/pgquery "$@"', "sh", statement, *params))

        deadline = time.monotonic() + 60
        while True:
            try:
                identity = query("select current_user,current_database(),host(inet_client_addr())")
                break
            except RuntimeError:
                if time.monotonic() >= deadline:
                    local = query("select 1", diagnostic_loopback=True)
                    raise RuntimeError(f"SQL using the template's POSTGRES_HOSTNAME failed; numeric loopback gave {local}")
                time.sleep(1)
        require(identity in ([["postgres", "postgres", "127.0.0.1"]], [["postgres", "postgres", "::1"]]),
                "SQL session did not use loopback with the template's credentials")
        for container in (app, db):
            hosts = docker("exec", container, "getent", "hosts", "localhost").stdout.decode().splitlines()
            require(hosts and all(ipaddress.ip_address(line.split()[0]).is_loopback for line in hosts),
                    "localhost did not resolve exclusively to loopback in both members")
        query("create table go_proof (marker text primary key)")
        require(query("insert into go_proof values ($1) returning marker", marker) == [[marker]] and
                query("select marker from go_proof") == [[marker]], "Committed row was not readable")
        deadline = time.monotonic() + 90
        while True:
            database, = json.loads(docker("inspect", db).stdout)
            health = database["State"].get("Health") or {}
            if health.get("Status") == "healthy" and any(
                    entry.get("ExitCode") == 0 and "accepting connections" in entry.get("Output", "")
                    for entry in health.get("Log", [])):
                break
            require(time.monotonic() < deadline, "PostgreSQL did not report a successful pg_isready check")
            time.sleep(1)
        require(config_hashes == {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in files},
                "Configuration changed during the run")
        images = state()
        return dict(project=project, template_revision=REVISION, config_sha256=config_hashes,
                    postgres_manifest=db_digest,
                    go_manifest=cached_manifest(STORE, images, GO_BASE)[0] if GO_BASE in images else None,
                    app_image=record["Image"], go=version, remote_user="vscode", workspace_test_and_save=True,
                    postgres_client=identity[0][2], committed_row=True, postgres_healthy=True,
                    app_ptrace=True, app_unconfined=True, database_ptrace_absent=True)

    print(f"Opening {project} in {work}", flush=True, file=sys.stderr)
    receipt = {}
    with serve(work, env, binary):
        require(empty() and image not in state(), "Project or tag already in use")
        if editor:
            require("vscode" not in docker("volume", "ls", "-q").stdout.decode().splitlines(),
                    "Private editor cache name is already in use")
        try:
            start = time.monotonic()
            if editor:
                from verify_pod_editor import verify_editor

                def check_open_editor():
                    app = compose("ps", "-q", "app").stdout.decode().strip()
                    inspected, = json.loads(docker("inspect", app).stdout)
                    require(any(m["Destination"] == "/vscode" and m.get("Name") == "vscode" and m["RW"]
                                for m in inspected["Mounts"]), "Missing writable external editor cache")
                    receipt.update(verify_workspace(app))

                receipt["editor"] = verify_editor(work, workspace, None, env, check_open_editor, reopen=True)
            else:
                opened = json.loads(dev("up", "--log-level", "trace", timeout=1500))
                receipt["devcontainer_up_seconds"] = round(time.monotonic() - start, 2)
                require(opened.get("outcome") == "success" and opened.get("remoteUser") == "vscode",
                        "Expected the Go workspace to open as vscode")
                receipt.update(verify_workspace(opened["containerId"]))
        finally:
            compose("down", "--volumes", "--remove-orphans", timeout=240)
            require(empty(), "Teardown retained project resources")
            if editor and "vscode" in docker("volume", "ls", "-q").stdout.decode().splitlines():
                volume, = json.loads(docker("volume", "inspect", "vscode").stdout)
                require(volume["Name"] == "vscode" and Path(volume["Mountpoint"]).resolve(strict=True).parent ==
                        (work / "state/volumes/vscode").resolve(strict=True), "Unexpected editor cache location")
                docker("volume", "rm", "vscode")
                require("vscode" not in docker("volume", "ls", "-q").stdout.decode().splitlines(),
                        "Private editor cache survived teardown")
            if image in state():
                built, = json.loads(docker("image", "inspect", image).stdout)
                labels = built["Config"].get("Labels") or {}
                require(labels.get("com.docker.compose.project") == project and
                        labels.get("com.docker.compose.service") == "app" and
                        state()[image]["digest"] == built["Id"], "App tag identity changed before cleanup")
                docker("image", "rm", "--no-prune", image)
                require(image not in state(), "Project image tag survived teardown")
    return dict(receipt, project_cleanup=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--template", required=True, type=Path, help="devcontainers/templates Git checkout")
    parser.add_argument("--dockair", type=Path, default=ROOT / "bin/dockair")
    parser.add_argument("--cli", type=Path, default=CLI)
    parser.add_argument("--editor", action="store_true", help="cold-open and save through the installed VS Code extension")
    args = parser.parse_args()
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", args.dockair], check=True)
    os.umask(0o077)
    signal.signal(signal.SIGTERM, lambda signum, frame: sys.exit(128 + signum))
    work = Path(tempfile.mkdtemp(prefix="da-gopg-", dir="/private/tmp"))
    try:
        result = verify(work, args.dockair.absolute(), args.template.resolve(strict=True), args.cli.resolve(strict=True), args.editor)
    except BaseException:
        print("Private diagnostics retained in", work, file=sys.stderr)
        raise
    shutil.rmtree(work)
    print(json.dumps(result))

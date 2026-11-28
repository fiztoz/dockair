#!/usr/bin/env python3
"""Open a private Compose workspace through the installed opt-in gateway.

Requires Docker Compose, Node, the Dev Containers CLI and cached python:3.12-alpine.
"""
import argparse
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
import tempfile

from verification_gateway import require, run, serve

ROOT = Path(__file__).resolve().parents[2]
DEFAULT_CLI = ROOT / "examples/devcontainers/node_modules/@devcontainers/cli/devcontainer.js"


def verify(work, binary, cli):
    require(binary.is_symlink() and (binary.resolve().parent / "dockair-pod/SHA256SUMS").is_file(),
            "Pass PREFIX/bin/dockair from install.sh --with-pod")
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", binary.resolve()], check=True)
    plugin = shutil.which("docker-compose")
    require(plugin and cli.is_file(), "Docker Compose and the Dev Containers CLI are required")
    project = "devbind-" + secrets.token_hex(5)
    workspace = work / "workspace"
    workspace.mkdir()
    config_dir = workspace / ".devcontainer"
    config_dir.mkdir()
    model = workspace / "compose.yaml"

    def write_model(consistency):
        # Compose 5.8 transmits Consistency on its structured Mount API path.
        bind = {"type": "bind", "source": str(workspace), "target": "/workspace", "consistency": consistency,
                "bind": {"create_host_path": False}}
        app = {"image": "python:3.12-alpine", "pull_policy": "never", "command": ["sleep", "infinity"], "volumes": [bind]}
        model.write_text(json.dumps({"name": project, "services": {"app": app}}))

    (config_dir / "devcontainer.json").write_text(json.dumps({
        "name": "Private workspace", "dockerComposeFile": "../compose.yaml", "service": "app",
        "workspaceFolder": "/workspace", "userEnvProbe": "none"}))
    plugins = work / "docker-config/cli-plugins"
    plugins.mkdir(parents=True)
    (plugins / "docker-compose").symlink_to(plugin)
    buildx = shutil.which("docker-buildx")
    if buildx:
        (plugins / "docker-buildx").symlink_to(buildx)
    (plugins.parent / "config.json").write_text('{"auths":{"dockair.invalid":{}}}')
    env = {k: os.environ[k] for k in ("HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "PATH") if k in os.environ}
    env.update(DOCKER_HOST="unix://" + str(work / "docker.sock"), DOCKER_CONFIG=str(plugins.parent),
               DOCKAIR_HOME=str(work / "state"), DOCKAIR_ENGINE_POD_PROJECT=project,
               COMPOSE_PROJECT_NAME=project, DOCKAIR_DEFAULT_NETWORK_ANCHOR="0")
    docker = lambda *args, **kw: run(["docker", *args], env, **kw)
    compose = lambda *args, **kw: docker("compose", "-f", str(model), "-p", project, *args, **kw)
    select = ["--filter", "label=com.docker.compose.project=" + project]
    challenge, reply = secrets.token_hex(24), secrets.token_hex(24)
    (workspace / "host-bytes").write_text(challenge)
    write_model("consistent")
    with serve(work, env, binary):
        try:
            # An explicit strict bind must be rejected during create, before any guest exists.
            failed = subprocess.run(["docker", "compose", "-f", model, "-p", project, "create", "--no-build"],
                                    env=env, capture_output=True, timeout=120)
            require(failed.returncode != 0 and b"immediate host/guest consistency" in failed.stderr,
                    "Unexpected strict create result: " + failed.stderr.decode(errors="replace")[-750:])
            require(not docker("ps", "-aq", *select).stdout.strip() and
                    not (work / "state/pods" / project / "state.json").exists(), "Strict create launched or retained a guest")
            write_model("delegated")
            opened = run(["node", str(cli), "up", "--workspace-folder", str(workspace),
                          "--user-data-folder", str(work / "devcontainer-data")], env, timeout=600)
            result = json.loads(opened.stdout)
            require(result.get("outcome") == "success" and result.get("containerId"), "Dev Containers up failed")
            cid = result["containerId"]
            row, = json.loads(docker("inspect", cid).stdout)
            mounts = [m for m in row["HostConfig"].get("Mounts", []) if m.get("Target") == "/workspace"]
            binds = row["HostConfig"].get("Binds") or []
            short = any(b.startswith(str(workspace) + ":/workspace:") and "delegated" in b.split(":")[-1].split(",")
                        for b in binds)
            structured = len(mounts) == 1 and mounts[0].get("Source") == str(workspace) and mounts[0].get("Consistency") == "delegated"
            require((short or structured) and row["State"]["Running"] and
                    row["Config"]["Labels"].get("com.docker.compose.project") == project and
                    row["Config"]["Labels"].get("com.docker.compose.service") == "app",
                    "Inspect did not retain the delegated workspace bind")
            run(["node", str(cli), "exec", "--workspace-folder", str(workspace), "sh", "-ec",
                 'test "$(cat /workspace/host-bytes)" = "$1"; printf %s "$2" > /workspace/guest-bytes',
                 "sh", challenge, reply], env, timeout=150)
            require((workspace / "guest-bytes").read_text() == reply, "Dev Containers exec did not write host bytes")
        finally:
            compose("down", "--remove-orphans", "--volumes", timeout=240)
            for args in (("ps", "-aq"), ("network", "ls", "-q"), ("volume", "ls", "-q")):
                require(not docker(*args, *select).stdout.strip(), "Project cleanup retained " + args[0])
    print(json.dumps({"devcontainer_delegated_workspace": True, "strict_create_rejected": True,
                      "project_cleanup": True}))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dockair", required=True, type=Path, help="installed PREFIX/bin/dockair")
    parser.add_argument("--devcontainer", type=Path, default=DEFAULT_CLI, help="path to devcontainer.js")
    args = parser.parse_args()
    os.umask(0o077)
    work = Path(tempfile.mkdtemp(prefix="da-devbind-", dir="/private/tmp"))
    try:
        verify(work, args.dockair.absolute(), args.devcontainer.resolve(strict=True))
    except BaseException:
        print("Private diagnostics retained in", work, file=sys.stderr)
        raise
    shutil.rmtree(work)

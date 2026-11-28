#!/usr/bin/env python3
"""Exercise a shared pod from Docker, the Dev Containers CLI and optionally VS Code."""
import argparse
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

from verification_gateway import require, run, serve

ROOT = Path(__file__).resolve().parents[2]
BINARY = ROOT / "bin/dockair"
DEV_CLI = ROOT / "examples/devcontainers/node_modules/@devcontainers/cli/devcontainer.js"


def verify(work, editor=False, live_replacement=False):
    project = "editpod-" + secrets.token_hex(5)
    checkout = work / "checkout"
    checkout.mkdir(mode=0o700)
    plugins = work / "docker-config/cli-plugins"
    plugins.mkdir(parents=True, mode=0o700)
    (plugins / "docker-compose").symlink_to(shutil.which("docker-compose"))
    (plugins.parent / "config.json").write_text('{"auths":{"dockair.invalid":{}}}')
    env = {k: v for k, v in os.environ.items() if not k.startswith(("DOCKER_", "DOCKAIR_", "COMPOSE_"))}
    env.update(DOCKER_HOST="unix://" + str(work / "docker.sock"), DOCKER_CONFIG=str(plugins.parent),
               DOCKAIR_HOME=str(work / "state"), DOCKAIR_POD_HOST=str(ROOT / "runtime/pod/host.py"),
               DOCKAIR_DEFAULT_NETWORK_ANCHOR="0", PYTHONDONTWRITEBYTECODE="1")
    paths = checkout / ".devcontainer"
    paths.mkdir()
    config = paths / "devcontainer.json"
    config.write_text(json.dumps({"name": "Pod workspace", "dockerComposeFile": "../compose.yaml", "service": "app",
                                  "workspaceFolder": "/workspace", "userEnvProbe": "none",
                                  "remoteEnv": {"DOCKAIR_EDITOR_TEST": "devcontainer"},
                                  "postStartCommand": ["sh", "-c", "printf started > /workspace/devcontainer-start"]}))
    model = {"name": project, "services": {"db": {"image": "postgres:17.6-alpine", "restart": "unless-stopped",
                                 "environment": {"POSTGRES_PASSWORD": secrets.token_hex(16)}},
                          "app": {"image": "swift:6.3-noble", "network_mode": "service:db",
                                  "command": ["sh", "-c", "echo starting; while [ ! -f /workspace/emit-ready ]; "
                                              "do sleep 0.1; done; echo editor-ready >&2; exec sleep infinity"],
                                  "working_dir": "/workspace",
                                  "labels": {"devcontainer.local_folder": str(checkout),
                                             "devcontainer.config_file": str(config)},
                                  "volumes": [str(checkout) + ":/workspace"]}}}
    if live_replacement:
        from verify_replacement import prepare
        prepare(model, checkout)
    compose = checkout / "compose.yaml"
    compose.write_text(json.dumps(model))
    pod = [BINARY, "compose", "-p", project, "-f", compose, "pod"]
    select = ["--filter", "label=com.docker.compose.project=" + project]
    docker = lambda *args, **kwargs: run(["docker", *args], env, **kwargs)
    opened = False
    try:
        opened = True
        run([*pod, "up", *(["--live-replacement"] if live_replacement else [])], env, timeout=600)
        with serve(work, env, BINARY):
            ids = docker("ps", "-aq", "--no-trunc", *select).stdout.splitlines()
            require(len(ids) == 2 and all(re.fullmatch(rb"[a-f0-9]{64}", i) for i in ids), "Expected two Docker IDs")
            app, db = [json.loads(docker("inspect", project + "-" + key + "-1").stdout)[0] for key in ("app", "db")]
            cid = app["Id"]
            require(set(ids) == {cid.encode(), db["Id"].encode()} and app["State"]["Running"], "Invalid pod inspect")
            require(app["HostConfig"]["NetworkMode"] == "container:" + db["Id"], "Missing namespace provider")
            require(any(m["Destination"] == "/workspace" and m["Source"] == str(checkout) for m in app["Mounts"]),
                    "Missing workspace bind in Docker inspect")
            require(docker("compose", "-f", compose, "-p", project, "ps", "-q", "app").stdout.strip() == cid.encode(),
                    "Docker Compose could not discover the app")
            # Observe stdout before releasing stderr. Two independent guest pipes do not
            # define which write arrives first when a process writes to them back to back.
            require(docker("logs", cid).stdout == b"starting\n", "Missing initial stdout log")
            (checkout / "emit-ready").touch()
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                logs = docker("logs", "--tail", "1", cid)
                if not logs.stdout and logs.stderr == b"editor-ready\n":
                    break
                time.sleep(0.2)
            else:
                raise RuntimeError("Docker logs lost the observed channel or line order")
            data = bytes(range(256)) * 8192
            result = docker("exec", "-i", cid, "sh", "-c", "cat; printf 'diagnostic' >&2; exit 37",
                            payload=data, status=37)
            require(result.stdout == data and result.stderr == b"diagnostic", "Exec lost bytes or mixed streams")
            result = docker("exec", "-u", "65534:65534", "-w", "/tmp", "-e", "POD_VALUE=value with spaces",
                            cid, "sh", "-c", 'printf "%s|%s|%s" "$(id -u)" "$PWD" "$POD_VALUE"')
            require(result.stdout == b"65534|/tmp|value with spaces", "Guest exec lost its user, cwd or environment")
            docker("exec", "-t", cid, "sh", "-c", "test -t 1")
            ready = run(["node", DEV_CLI, "up", "--expect-existing-container", "--workspace-folder", checkout,
                         "--user-data-folder", work / "devcontainer-data"], env, timeout=150)
            response = json.loads(ready.stdout)
            require(response.get("outcome") == "success" and response.get("containerId") == cid,
                    "Dev Containers up did not reuse the running pod member")
            require((checkout / "devcontainer-start").read_text() == "started",
                    "Dev Containers postStartCommand did not run in the mounted workspace")
            challenge = secrets.token_hex(20)
            run(["node", DEV_CLI, "exec", "--workspace-folder", checkout, "sh", "-c",
                 'test "$DOCKAIR_EDITOR_TEST" = devcontainer && test "$PWD" = /workspace && printf %s "$1" > cli-save',
                 "sh", challenge], env, timeout=150)
            require((checkout / "cli-save").read_text() == challenge, "Dev Containers CLI did not save in the pod")
            def replace_database():
                from verify_replacement import upgrade
                upgrade(docker, run, env, model, compose, pod, work, cid, db["Id"])

            if editor:
                from verify_pod_editor import verify_editor
                verify_editor(work, checkout, project + "-app-1", env, replace_database if live_replacement else None)
            elif live_replacement:
                replace_database()
        # A gateway restart must discover the same live process without restarting the VM.
        with serve(work, env, BINARY):
            require(docker("inspect", "--format", "{{.Id}}", cid).stdout.strip() == cid.encode(), "Pod ID changed")
            require(docker("exec", cid, "cat", "/workspace/cli-save").stdout.decode() == challenge, "Lost editor state")
            run([*pod, "down", "--volumes"], env)
            opened = False
            require(docker("ps", "-aq", *select).stdout.strip() == b"", "Stopped pod remains in Docker")
            require(subprocess.run(["docker", "inspect", cid], env=env, capture_output=True).returncode != 0,
                    "Stale pod identity still resolves")
        print(json.dumps({"docker_ps_inspect": True, "compose_ps": True, "binary_bytes": len(data), "exit": 37,
                          "devcontainer_up_existing": True, "devcontainer_workspace_save": True,
                          "vscode_attach_and_save": editor,
                          "live_provider_replacement": live_replacement,
                          "gateway_restart_same_id": True, "down_removed_ids": True}))
    finally:
        if opened and (work / "state/pods" / project / "owner.json").exists():
            run([*pod, "down", "--volumes"], env)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--editor", action="store_true", help="open an isolated VS Code window and verify a remote save")
    parser.add_argument("--live-replacement", action="store_true", help="upgrade PostgreSQL while the editor stays live")
    args = parser.parse_args()
    os.umask(0o077)
    work = Path(tempfile.mkdtemp(prefix="da-edit-", dir="/private/tmp"))
    try:
        verify(work, args.editor, args.live_replacement)
    except BaseException:
        print("Diagnostic directory:", work, file=sys.stderr)
        raise
    shutil.rmtree(work)

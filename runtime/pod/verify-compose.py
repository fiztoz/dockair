#!/usr/bin/env python3
"""Run the real Compose pod lifecycle with isolated work, credentials and volume state."""
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
BINARY = ROOT / "bin/dockair"
SQL = """from stackdb import connect_postgres
import json,sys
with connect_postgres() as db:
    print(json.dumps(db.execute(sys.argv[1], sys.argv[2:])))
"""
IDENTITY = ("cat /proc/sys/kernel/random/boot_id; "
            "for ns in net pid mnt; do readlink /proc/self/ns/$ns; done; "
            "sed 's/^.*) //' /proc/1/stat | cut -d' ' -f20")


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def qualify(work):
    example = work / "examples/compose-pod"
    example.mkdir(parents=True)
    shutil.copyfile(ROOT / "examples/compose-pod/compose.yaml", example / "compose.yaml")
    client = work / "examples/compose-stack/bootstrap"
    client.mkdir(parents=True)
    shutil.copyfile(ROOT / "examples/compose-stack/bootstrap/stackdb.py", client / "stackdb.py")
    state = work / "state"
    tag = secrets.token_hex(12)
    project = "podcheck-" + tag
    cfg = work / "docker-config"
    plugins = cfg / "cli-plugins"
    plugins.mkdir(parents=True)
    (plugins / "docker-compose").symlink_to(shutil.which("docker-compose"))
    (cfg / "config.json").write_text('{"auths":{"dockair.invalid":{}}}')
    env = dict(os.environ, DOCKAIR_HOME=str(state), DOCKER_CONFIG=str(cfg), POD_DB_PASSWORD=secrets.token_hex(24))
    env.pop("COMPOSE_PROFILES", None)
    env.pop("COMPOSE_FILE", None)
    opened = False

    def command(*args, fail=True):
        result = subprocess.run([BINARY, "compose", "-p", project, "-f", example / "compose.yaml", "pod", *args],
                                stdin=subprocess.DEVNULL, capture_output=True, cwd=example, env=env, timeout=600)
        if fail and result.returncode:
            raise RuntimeError(f"pod {args[0]} exited {result.returncode}: " +
                               result.stderr.decode(errors="replace")[-2400:])
        return result

    def view():
        return json.loads(command("status").stdout)

    def identity(service):
        fields = command("exec", service, "/bin/sh", "-ec", IDENTITY).stdout.decode().splitlines()
        check(len(fields) == 5 and fields[1].startswith("net:[") and fields[2].startswith("pid:[")
              and fields[3].startswith("mnt:["), "Invalid member namespace information")
        return fields

    def query(statement, *args):
        return json.loads(command("exec", "app", "python", "-c", SQL, statement, *args).stdout)

    def ready(restarts=0):
        deadline = time.monotonic() + 55
        while time.monotonic() < deadline:
            report = view()["members"]["db"]
            if report["state"] == "error":
                raise RuntimeError(report.get("error") or "Database member failed")
            if report["state"] == "running" and report["restartCount"] >= restarts:
                result = command("exec", "app", "python", "-c", SQL, "select 1", fail=False)
                if result.returncode == 0 and json.loads(result.stdout) == [["1"]]:
                    return report
            time.sleep(0.4)
        raise RuntimeError("Database never accepted authenticated loopback SQL: " +
                           command("logs", "db", fail=False).stderr.decode(errors="replace")[-1500:])

    try:
        opened = True
        initial = json.loads(command("up").stdout)
        ready()
        first_app, first_db = identity("app"), identity("db")
        check(first_app[:2] == first_db[:2] and first_app[2] != first_db[2] and first_app[3] != first_db[3],
              "Expected one boot and netns plus distinct PID and mount namespaces")
        check(json.loads(command("up").stdout)["generation"] == initial["generation"], "Second up replaced a live pod")
        denied = command("exec", "app", "env", "PGPASSWORD=deliberately-wrong", "python", "-c", SQL, "select 1",
                         fail=False)
        check(denied.returncode and b"28P01" in denied.stderr, "Database did not reject the incorrect password")
        query("create table proof (value text primary key)")
        query("insert into proof values ($1)", tag)
        (example / "edit.txt").write_text(tag)
        check(command("exec", "app", "cat", "/workspace/edit.txt").stdout.decode() == tag, "Host edit absent")
        command("exec", "app", "/bin/sh", "-ec", "cp /workspace/edit.txt /workspace/saved.txt; echo private >/app-only")
        check((example / "saved.txt").read_text() == tag, "Workspace save was lost")
        command("exec", "db", "/bin/sh", "-ec", "test ! -e /app-only")
        command("exec", "db", "/bin/sh", "-ec", "echo retained >/var/tmp/before-restart")
        raw = command("exec", "app", "python", "-c", "import sys;sys.stdout.buffer.write(bytes(range(256)));"
                      "sys.stderr.buffer.write(b'err\\x00\\xff');sys.exit(37)", fail=False)
        check(raw.returncode == 37 and raw.stdout == bytes(range(256)) and raw.stderr == b"err\x00\xff",
              "Guest exit status or binary stdout/stderr changed")
        # PostgreSQL handles SIGQUIT on its primary process as immediate shutdown.
        command("exec", "db", "/bin/sh", "-c", "kill -QUIT 1", fail=False)
        recovered = ready(restarts=1)
        second_db = identity("db")
        second_app = identity("app")
        check(second_app[:3] == first_app[:3] and second_app[4] == first_app[4]
              and second_db[:2] == first_db[:2] and second_db[4] != first_db[4],
              f"Unexpected member identities after restart: app {first_app} -> {second_app}, db {first_db} -> {second_db}")
        check(query("select value from proof") == [[tag]], "Committed row lost through PostgreSQL restart")
        check(command("exec", "db", "cat", "/var/tmp/before-restart").stdout == b"retained\n",
              "The restarted service lost its writable root")
        check(command("logs", "app").stdout.count(b"editor-ready") == 1, "Editor was restarted")
        command("down")
        check(view()["state"] == "stopped", "Pod did not stop")
        replacement = json.loads(command("up").stdout)
        ready()
        check(replacement["generation"] != initial["generation"] and identity("app")[0] != first_app[0],
              "A fresh up did not boot a new VM")
        check(query("select value from proof") == [[tag]], "Named volume lost data across down/up")
        command("down", "--volumes")
        opened = False
        check(view()["state"] == "stopped", "Pod survived down --volumes")
        check(not list(state.rglob("*.ext4")), "Pod-owned ext4 volume remained")
        print(json.dumps({"project": project, "loopback_sql": True, "unauthorized_sqlstate": "28P01",
                          "editor_preserved": True, "db_restarts": recovered["restartCount"],
                          "row_survived_new_vm": True, "guest_exit_code": raw.returncode, "volume_removed": True}))
    finally:
        if opened and (state / "pods" / project / "owner.json").exists():
            command("down", "--volumes")


if __name__ == "__main__":
    os.umask(0o077)
    work = Path(tempfile.mkdtemp(prefix="dockair-pod-acceptance-", dir="/private/tmp"))
    try:
        qualify(work)
    except BaseException:
        print("Pod verification diagnostics retained in", work, file=sys.stderr)
        raise
    shutil.rmtree(work)

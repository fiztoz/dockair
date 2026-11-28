#!/usr/bin/env python3
"""Exercise an installed DockAir CLI and its adjacent pod bundle from outside the checkout."""
import argparse
from contextlib import ExitStack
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

from verification_gateway import require, serve


ROOT = Path(__file__).resolve().parents[2]
SQL = """from stackdb import connect_postgres
import json,sys
with connect_postgres() as db:
    print(json.dumps(db.execute(sys.argv[1], sys.argv[2:])))
"""


def verify(work, binary, live_follower, live_owner, replace_owner=None, replace_provider=None):
    bundled = binary.resolve().parent / "dockair-pod"
    require(binary.is_symlink() and (bundled / "SHA256SUMS").is_file(),
            "Pass PREFIX/bin/dockair from install.sh --with-pod")
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", binary.resolve()], check=True)
    checkout = work / "examples/compose-pod"
    client = work / "examples/compose-stack/bootstrap"
    client.mkdir(parents=True)
    checkout.mkdir(parents=True)
    model = checkout / "compose.yaml"
    shutil.copyfile(ROOT / "examples/compose-pod/compose.yaml", model)
    shutil.copyfile(ROOT / "examples/compose-stack/bootstrap/stackdb.py", client / "stackdb.py")
    if live_follower or live_owner or replace_owner:
        from verify_live_follower import prepare_monitor
        prepare_monitor(model)
    plugins = work / "docker-config/cli-plugins"
    plugins.mkdir(parents=True)
    plugin = shutil.which("docker-compose")
    require(plugin, "docker-compose is required for model normalization")
    (plugins / "docker-compose").symlink_to(plugin)
    (plugins.parent / "config.json").write_text('{"auths":{"dockair.invalid":{}}}')
    traps = work / "build-tools"
    traps.mkdir()
    for name in ("go", "swift", "swiftc", "xcrun"):
        tool = traps / name
        tool.write_text('#!/bin/sh\necho "$0" >> "$DOCKAIR_VERIFY_BUILD_CALLS"\nexit 79\n')
        tool.chmod(0o700)
    password = secrets.token_hex(24)
    project = "installed-" + secrets.token_hex(5)
    sock = str(work / "docker.sock")
    env = {key: os.environ[key] for key in ("HOME", "USER", "LOGNAME", "TMPDIR", "LANG") if key in os.environ}
    env.update(PATH=os.pathsep.join((str(traps), str(binary.parent), os.environ["PATH"])),
               DOCKAIR_VERIFY_BUILD_CALLS=str(work / "build-calls"), DOCKER_CONFIG=str(plugins.parent),
               DOCKER_HOST="unix://" + sock, DOCKAIR_SOCKET=sock, DOCKAIR_HOME=str(work / "state"),
               DOCKAIR_DEFAULT_NETWORK_ANCHOR="0", POD_DB_PASSWORD=password)
    server_env = dict(env, DOCKAIR_ENGINE_POD_PROJECT=project)

    def run(*args, check=True, timeout=180, payload=None):
        p = subprocess.run(args, cwd=checkout, env=env, capture_output=True, timeout=timeout,
                           input=payload, stdin=subprocess.DEVNULL if payload is None else None)
        if check and p.returncode:
            error = p.stderr.decode(errors="replace").replace(password, "[redacted]")
            raise RuntimeError(f"{Path(args[0]).name} {args[1]} exited {p.returncode}: {error[-1800:]}")
        return p

    def compose(*args, **kwargs):
        return run("dockair", "compose", "-f", model, "-p", project, *args, **kwargs)

    def ids(state):
        result = {}
        for name in ("db", "app"):
            cid = compose("ps", "-a", "-q", name).stdout.decode().strip()
            row, = json.loads(run("docker", "inspect", cid).stdout)
            labels = row["Config"]["Labels"]
            require(row["State"]["Status"] == state and labels["com.docker.compose.service"] == name and
                    labels["com.docker.compose.project"] == project, f"Unexpected {name} state or ownership")
            result[name] = row["Id"]
            if name == "app":
                require(row["HostConfig"]["NetworkMode"] == "container:" + result["db"],
                        "App did not join the database network namespace")
        return result

    def sql(query, *args):
        return json.loads(compose("exec", "-T", "app", "python", "-c", SQL, query, *args).stdout)

    def ready():
        deadline = time.monotonic() + 70
        while time.monotonic() < deadline:
            probe = compose("exec", "-T", "app", "python", "-c", SQL, "select 1", check=False, timeout=20)
            if probe.returncode == 0 and json.loads(probe.stdout) == [["1"]]:
                return
            time.sleep(0.5)
        raise RuntimeError("Timed out waiting for authenticated loopback SQL")

    def namespaces():
        rows = [compose("exec", "-T", name, "sh", "-ec",
                        "cat /proc/sys/kernel/random/boot_id; readlink /proc/self/ns/net; readlink /proc/self/ns/pid"
                        ).stdout.decode().splitlines() for name in ("db", "app")]
        db, app = rows
        require(len(db) == len(app) == 3 and db[:2] == app[:2] and db[1].startswith("net:[") and
                db[2].startswith("pid:[") and app[2].startswith("pid:[") and db[2] != app[2],
                "Expected a shared boot and network namespace with separate PID namespaces")
        return db[0]

    def after_down(keep_volume):
        filters = ["--filter", "label=com.docker.compose.project=" + project]
        for args in [("ps", "-aq"), ("network", "ls", "-q")]:
            require(not run("docker", *args, *filters).stdout.strip(), "Residual project " + args[0])
        volumes = run("docker", "volume", "ls", "-q", *filters).stdout.decode().splitlines()
        require(volumes == ([project + "_pgdata"] if keep_volume else []), "Unexpected named volume inventory")

    os.chdir(checkout)
    marker = secrets.token_hex(12)
    with serve(work, env, binary):
        if replace_owner == "dockair":
            from verify_no_deps import verify_no_deps
            verify_no_deps(work, project, run)
        stock_name = project + "-stock"
        try:
            result = run("docker", "run", "--rm", "--pull", "never", "--network", "none", "--name", stock_name,
                         "--label", "dockair.verify.owner=" + project, "alpine:3.22", "printf", "%s", marker)
            require(result.stdout.decode() == marker, "Default gateway failed to run the stock Alpine container")
            require(not (work / "state/pods").exists(), "The default gateway created a pod for the stock container")
        finally:
            remaining = run("docker", "ps", "-aq", "--no-trunc", "--filter", "label=dockair.verify.owner=" + project)
            for cid in remaining.stdout.decode().splitlines():
                row, = json.loads(run("docker", "inspect", cid).stdout)
                require(row["Name"] == "/" + stock_name and row["Id"] == cid, "Unexpected stock fixture identity")
                run("docker", "rm", "-f", cid)
    membership = {}
    with ExitStack() as gateway:
        def restart_gateway():
            gateway.close()
            gateway.enter_context(serve(work, server_env, binary.resolve()))
        restart_gateway()
        try:
            if replace_owner or replace_provider:
                client_name = replace_owner or replace_provider
                if replace_provider:
                    from verify_provider_network_change import verify_group
                    proof = verify_group(model, project, run, client_name, marker, SQL, restart_gateway)
                else:
                    from verify_owner_network_change import verify_network_change
                    proof = verify_network_change(model, project, run, client_name, marker, SQL, restart_gateway)
                after_down(False)
                require(not (work / "build-calls").exists(), "Installed runtime invoked a build tool")
                require(not (bundled / "__pycache__").exists(), "Runtime modified the installed bundle")
                print(json.dumps(dict(project=project, client=client_name + " compose",
                                      stock_no_deps_checked=replace_owner == "dockair", **proof)))
                return
            compose("up", "-d", timeout=420)
            first = ids("running")
            pod = json.loads(compose("pod", "status").stdout)
            require(pod["state"] == "running" and set(pod["members"]) == set(first), "Installed pod status failed")
            ready()
            boot = namespaces()
            sql("create table installed_proof (value text)")
            sql("insert into installed_proof values ($1)", marker)
            if live_follower:
                from verify_live_follower import leave_orphan, verify_membership
                membership = verify_membership(model, project, run, compose, first, marker, restart_gateway)
            if live_owner:
                from verify_live_owner import verify_owner
                membership.update(verify_owner(model, project, run, compose, first, marker, restart_gateway))
            compose("up", "-d", timeout=300)
            require(ids("running") == first and namespaces() == boot, "Repeat up replaced a member or VM")
            started = sql("select pg_postmaster_start_time()::text")
            contents = model.read_text()
            field = "      PGHOST: 127.0.0.1"
            require(contents.count(field) == 1, "Expected one app environment in the Compose example")
            model.write_text(contents.replace(field, field + "\n      DOCKAIR_UPDATE: " + json.dumps(marker)))
            compose("up", "-d", "app", timeout=300)
            updated = ids("running")
            require(updated["db"] == first["db"] and updated["app"] != first["app"] and namespaces() == boot and
                    compose("exec", "-T", "app", "printenv", "DOCKAIR_UPDATE").stdout.decode().strip() == marker and
                    sql("select pg_postmaster_start_time()::text") == started and
                    sql("select value from installed_proof") == [[marker]], "App update interrupted PostgreSQL")
            compose("stop")
            require(ids("exited") == updated, "Stop changed service identities")
            compose("start", timeout=300)
            ready()
            require(ids("running") == updated and sql("select value from installed_proof") == [[marker]],
                    "Stop/start lost an identity or the seeded row")
            compose("down", timeout=240)
            after_down(True)
            compose("up", "-d", timeout=420)
            ready()
            require(set(updated.values()).isdisjoint(ids("running").values()) and namespaces() != boot and
                    sql("select value from installed_proof") == [[marker]], "Fresh up failed to reuse pgdata")
            if live_follower:
                orphan = leave_orphan(model, compose)
                current = ids("running")
                blocked = compose("down", "--volumes", check=False, timeout=240)
                require(blocked.returncode != 0 and ids("running") == current and
                        sql("select value from installed_proof") == [[marker]],
                        "Default down disturbed the running owner of an undeclared follower")
                compose("down", "--remove-orphans", "--volumes", timeout=240)
                require(run("docker", "inspect", orphan, check=False).returncode != 0, "Teardown retained the orphan")
                membership["yaml_removal_clean"] = True
            else:
                compose("down", "--volumes", timeout=240)
            after_down(False)
        except BaseException:
            if replace_owner or replace_provider:
                original = model.parent / "cleanup-compose.yaml"
                cleanup = run(replace_owner or replace_provider, "compose", "-f", original if original.exists() else model, "-p", project,
                              "down", "--remove-orphans", "--volumes", check=False, timeout=240)
            else:
                cleanup = compose("down", *(["--remove-orphans"] if live_follower else []), "--volumes", check=False, timeout=240)
            if cleanup.returncode:
                print("Private project cleanup also failed", file=sys.stderr)
            raise
    require(not (work / "build-calls").exists(), "Installed runtime invoked a compiler or build driver")
    require(not (bundled / "__pycache__").exists(), "Runtime modified the installed bundle")
    print(json.dumps({"project": project, "services": sorted(first), "default_stock_alpine": True, "shared_loopback_sql": True,
                      "idempotent_up": True, "app_update_preserved_postmaster": True,
                      "stop_start_stable": True, "pgdata_survived_new_vm": True,
                      "down_volumes_clean": True, "build_tool_calls": 0, **membership}))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dockair", required=True, type=Path, help="installed PREFIX/bin/dockair")
    parser.add_argument("--live-follower", action="store_true", help="add and remove a service while a SQL session stays open")
    parser.add_argument("--live-owner", action="store_true", help="add a new VM to the running database network")
    parser.add_argument("--replace-owner", choices=["dockair", "docker"],
                        help="use this Compose client to move an existing worker VM between project networks")
    parser.add_argument("--replace-provider", choices=["dockair", "docker"],
                        help="move a running database and its namespace follower while another VM serves requests")
    options = parser.parse_args()
    if (options.replace_owner or options.replace_provider) and (options.live_follower or options.live_owner or
                                                               (options.replace_owner and options.replace_provider)):
        parser.error("each network replacement check exercises a separate project")
    binary = options.dockair.absolute()
    os.umask(0o077)
    def terminate(signum, _frame):
        raise SystemExit(128 + signum)
    signal.signal(signal.SIGTERM, terminate)
    work = Path(tempfile.mkdtemp(prefix="da-inst-", dir="/private/tmp"))
    try:
        verify(work, binary, options.live_follower, options.live_owner, options.replace_owner, options.replace_provider)
    except BaseException:
        print("Private installed Compose diagnostics retained in", work, file=sys.stderr)
        raise
    os.chdir("/")
    shutil.rmtree(work)

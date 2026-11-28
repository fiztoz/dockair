#!/usr/bin/env python3
"""Verify ordinary Docker Compose cold create, start and down on an explicitly selected Engine pod project.

Requires a running Apple Container service, locally cached ARM64 postgres:17.6-alpine
and python:3.12-alpine, Docker Compose, and a signed DockAir CLI.
"""
import argparse
import concurrent.futures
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
from verify import PACKAGE, cached_manifest

ROOT = PACKAGE.parents[1]
SQL = """from stackdb import connect_postgres
import json,sys
with connect_postgres() as db:
    print(json.dumps(db.execute(sys.argv[1], sys.argv[2:])))
"""
NAMESPACE = "cat /proc/sys/kernel/random/boot_id; readlink /proc/self/ns/net; readlink /proc/self/ns/pid"
CHECK_READ_ONLY = """import errno
try:
    with open('/external-proof/write-probe', 'x'):
        pass
except OSError as error:
    if error.errno != errno.EROFS:
        raise
else:
    raise RuntimeError('read-only volume accepted a write')
"""


def verify(work, binary, retag, external_volume, recreate_app):
    store = Path.home() / "Library/Application Support/com.apple.container"
    def refs():
        return json.loads((store / "state.json").read_bytes())
    stored = refs()
    python, alpine = "python:3.12-alpine", "alpine:3.22"
    images = {image: cached_manifest(store, stored, "docker.io/library/" + image)[0]
              for image in (["postgres:17.6-alpine", python] + ([alpine] if retag else []))}
    project = "coldpod-" + secrets.token_hex(5)
    db_volume, bridge = project + "_pgdata", project + "_default"
    external_name = project + "-external"
    external_label = "dockair.verify.owner=" + project
    external_owned = False
    alias = f"docker.io/library/{project}-app:retag"
    owned_image = None
    retag_proof = {}
    updates = []
    db_samples = []
    checkout = work / "examples/compose-pod"
    client = work / "examples/compose-stack/bootstrap"
    checkout.mkdir(parents=True)
    client.mkdir(parents=True)
    base = checkout / "compose.yaml"
    shutil.copyfile(ROOT / "examples/compose-pod/compose.yaml", base)
    shutil.copyfile(ROOT / "examples/compose-stack/bootstrap/stackdb.py", client / "stackdb.py")
    # A durable host witness catches an early start even if the gateway only
    # projects a "created" state in container inspect.
    witness = checkout / "app-starts"
    override = checkout / "witness.json"
    app_override = {"command": ["/bin/sh", "-ec", "echo started >> /workspace/app-starts; exec sleep infinity"]}
    if retag:
        require(alias not in stored, "The proposed test image reference is in use")
        app_override["image"] = alias
    overrides = {"services": {"app": app_override}}
    if external_volume:
        for service, read_only in (("db", False), ("app", True)):
            overrides["services"].setdefault(service, {})["volumes"] = [{
                "type": "volume", "source": "external_proof", "target": "/external-proof",
                "read_only": read_only, "volume": {"nocopy": True},
            }]
        overrides["volumes"] = {"external_proof": {"external": True, "name": external_name}}
    override.write_text(json.dumps(overrides))
    plugin = shutil.which("docker-compose")
    require(plugin, "Put the Docker Compose CLI plugin (docker-compose) on PATH")
    plugins = work / "docker-config/cli-plugins"
    plugins.mkdir(parents=True)
    (plugins / "docker-compose").symlink_to(plugin)
    (plugins.parent / "config.json").write_text('{"auths":{"dockair.invalid":{}}}')
    password = secrets.token_hex(24)
    env = {k: os.environ[k] for k in ("PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "DEVELOPER_DIR")
           if k in os.environ}
    env.update(POD_DB_PASSWORD=password, DOCKER_CONFIG=str(plugins.parent),
               DOCKER_HOST="unix://" + str(work / "docker.sock"), DOCKAIR_HOME=str(work / "state"),
               DOCKAIR_POD_HOST=str(PACKAGE / "host.py"), DOCKAIR_ENGINE_POD_PROJECT=project,
               DOCKAIR_DEFAULT_NETWORK_ANCHOR="0", PYTHONDONTWRITEBYTECODE="1")

    def docker(*args, check=True, timeout=120, operation=None):
        result = subprocess.run(["docker", *args], cwd=checkout, env=env, stdin=subprocess.DEVNULL,
                                capture_output=True, timeout=timeout)
        if check and result.returncode:
            error = result.stderr.decode(errors="replace").replace(password, "[redacted]")
            raise RuntimeError(f"docker {operation or args[0]} exited {result.returncode}: " + error[-1400:])
        return result

    def compose(*args, **kwargs):
        return docker("compose", "-p", project, "-f", base, "-f", override, *args,
                      operation="compose " + args[0], **kwargs)

    def external_inspect():
        if external_name not in docker("volume", "ls", "--quiet").stdout.decode().splitlines():
            return None
        result = docker("volume", "inspect", external_name)
        row, = json.loads(result.stdout)
        require(row["Name"] == external_name and (row.get("Labels") or {}).get("dockair.verify.owner") == project,
                "Refusing to use an external volume not owned by this verifier")
        return row

    def remove_external():
        nonlocal external_owned
        if external_owned:
            require(external_inspect() is not None, "Verifier external volume disappeared")
            docker("volume", "rm", external_name)
            require(external_inspect() is None, "Verifier external volume was not removed")
            external_owned = False

    def tag_from(source):
        nonlocal owned_image
        source_ref = "docker.io/library/" + source
        current = refs()
        require(current.get(alias) == owned_image and current.get(source_ref) == stored[source_ref],
                "The alias or its source changed outside the verifier")
        try:
            docker("image", "tag", source_ref, alias)
        finally:
            # A disconnect can happen after the Engine commits the tag. Only
            # claim the exact descriptor selected for this operation.
            if refs().get(alias) == stored[source_ref]:
                owned_image = stored[source_ref]
        require(owned_image == stored[source_ref], "Docker tagged an unexpected image descriptor")
        digest = docker("image", "inspect", "--format", "{{.Id}}", alias).stdout.decode().strip()
        require(digest == owned_image["digest"], "The alias and Docker image inspect disagree")
        return digest

    def remove_alias():
        nonlocal owned_image
        if owned_image is not None:
            require(refs().get(alias) == owned_image, "Refusing to remove an image alias that changed outside the verifier")
            docker("image", "rm", "--no-prune", alias)
            current = refs()
            require(alias not in current and all(current["docker.io/library/" + name] == stored["docker.io/library/" + name]
                                                for name in (python, alpine)), "Test image alias cleanup changed source tags")
            owned_image = None

    def services(state):
        ids = {}
        for service in ("db", "app"):
            result = compose("ps", "--all", "--quiet", service).stdout.decode().strip()
            require(len(result) == 64 and all(c in "0123456789abcdef" for c in result),
                    "Compose did not return one full ID for " + service)
            record, = json.loads(docker("inspect", result).stdout)
            require(record["Config"]["Labels"]["com.docker.compose.service"] == service and
                    record["State"]["Status"] == state, f"{service} did not report {state}")
            require(record["State"]["Running"] == (state == "running"), f"{service} reported inconsistent state")
            if service == "app":
                require(record["HostConfig"]["NetworkMode"] == "container:" + ids["db"],
                        "Compose lost the app's reference to the database namespace owner")
            ids[service] = result
        return ids

    def namespace():
        rows = [compose("exec", "-T", service, "/bin/sh", "-ec", NAMESPACE).stdout.decode().splitlines()
                for service in ("db", "app")]
        db, app = rows
        require(len(db) == len(app) == 3 and db[:2] == app[:2] and db[1].startswith("net:[")
                and db[2].startswith("pid:[") and app[2].startswith("pid:[") and db[2] != app[2],
                "Database and app do not have the expected boot, shared network and separate PID namespaces")
        return app[0]

    def sql(statement, *params):
        output = compose("exec", "-T", "app", "python", "-c", SQL, statement, *params).stdout
        return json.loads(output)

    def ready():
        deadline = time.monotonic() + 65
        while time.monotonic() < deadline:
            probe = compose("exec", "-T", "app", "python", "-c", SQL, "select 1", check=False, timeout=15)
            if probe.returncode == 0 and json.loads(probe.stdout) == [["1"]]:
                return
            time.sleep(0.4)
        raise RuntimeError("PostgreSQL never accepted authenticated loopback SQL from the app")

    def network():
        row, = json.loads(docker("network", "inspect", bridge).stdout)
        require(row["Name"] == bridge and row["Labels"]["com.docker.compose.project"] == project,
                "Missing the project-owned default network")
        return row["Id"]

    def generation_dir():
        record = work / "state/pods" / project / "state.json"
        directory = Path(json.loads(record.read_bytes())["directory"])
        require(directory.is_dir(), "Missing the private running generation")
        return directory

    def check_external_access(value):
        compose("exec", "-T", "db", "/bin/sh", "-ec", 'printf %s "$1" > /external-proof/marker', "sh", value)
        require(compose("exec", "-T", "app", "cat", "/external-proof/marker").stdout.decode() == value,
                "App could not read the external volume marker written by db")
        compose("exec", "-T", "--user", "0", "app", "python", "-c", CHECK_READ_ONLY)

    def after_down(keep_volume):
        label = "label=com.docker.compose.project=" + project
        require(not docker("ps", "-aq", "--filter", label).stdout.strip(), "Down left project containers")
        require(not docker("network", "ls", "-q", "--filter", label).stdout.strip(), "Down left a project network")
        volumes = docker("volume", "ls", "-q", "--filter", label).stdout.decode().splitlines()
        require(volumes == ([db_volume] if keep_volume else []), "Unexpected named volume inventory after down")
        pins = work / "state/engine-images" / project
        require(not pins.exists() or not any(pins.iterdir()), "Down retained a per-container image pin or staging file")

    clean = False
    marker = secrets.token_hex(16)
    try:
        with serve(work, env, binary):
            compose_version = docker("compose", "version", "--short").stdout.decode().strip()
            if external_volume:
                require(external_inspect() is None,
                        "Proposed external volume name is already in use")
                docker("volume", "create", "--label", external_label, external_name)
                external_owned = True
                external_row = external_inspect()
                require(external_row is not None and external_row["Driver"] == "local",
                        "External volume did not use the local driver")
                external_path = Path(external_row["Mountpoint"])
            if retag:
                original = tag_from(python)
            compose("create", "--pull", "never", timeout=400)
            first = services("created")
            first_network = network()
            require(not witness.exists(), "Compose create executed the app's entrypoint")
            if retag:
                pins = work / "state/engine-images" / project
                require(all((pins / cid / "root.ext4").is_file() for cid in first.values()),
                        "Compose create did not pin the members' images")
                require(docker("inspect", "--format", "{{.Image}}", first["app"]).stdout.decode().strip() == original,
                        "Compose create recorded an unexpected app image")
                replacement = tag_from(alpine)
                require(original != replacement, "The Python and Alpine test images have the same identity")
                # Compose up legitimately replaces containers when their tag changes.
                # Start requests the existing containers without reconciling their images.
                compose("start", timeout=400)
                require(docker("inspect", "--format", "{{.Image}}", first["app"]).stdout.decode().strip() == original,
                        "The existing container's image ID followed the changed tag")
                version = docker("exec", first["app"], "python", "--version").stdout.decode().strip()
                require(version.startswith("Python 3.12."), "The created app did not execute its original Python image")
                retag_proof = {"created_image_id": original, "moved_tag_image_id": replacement, "python": version}
            else:
                compose("up", "-d", timeout=400)
            require(services("running") == first and network() == first_network, "First up replaced a created identity")
            ready()
            boot = namespace()
            first_dir = generation_dir()
            volume, = json.loads(docker("volume", "inspect", db_volume).stdout)
            disk = Path(volume["Mountpoint"])
            disk_id = disk.stat().st_dev, disk.stat().st_ino
            require(witness.read_text().splitlines() == ["started"], "The app did not start exactly once")
            if external_volume:
                for service, writable in (("db", True), ("app", False)):
                    row, = json.loads(docker("inspect", first[service]).stdout)
                    mounts = [m for m in row["Mounts"] if m["Destination"] == "/external-proof"]
                    require(len(mounts) == 1 and mounts[0]["Type"] == "volume"
                            and mounts[0]["Name"] == external_name and mounts[0]["RW"] is writable,
                            service + " reported an incorrect external volume mount")
                check_external_access(marker)
                require(docker("volume", "rm", external_name, check=False).returncode != 0,
                        "Removing an attached external volume unexpectedly succeeded")
                require(external_inspect() is not None, "Attached external volume disappeared")
            sql("create table compose_engine_proof (value text primary key)")
            sql("insert into compose_engine_proof values ($1)", marker)
            compose("stop")
            require(services("exited") == first, "Stop lost a container identity")
            compose("start", timeout=400)
            ready()
            require(services("running") == first and namespace() == boot, "Start replaced the VM or container IDs")
            require(witness.read_text().splitlines() == ["started"] * 2, "Start did not restart the same app")
            require(sql("select value from compose_engine_proof") == [[marker]], "Stop/start lost the row")
        with serve(work, env, binary):
            require(services("running") == first and network() == first_network and namespace() == boot,
                    "Gateway restart changed the running project")
            require(sql("select value from compose_engine_proof") == [[marker]], "Gateway restart lost the row")
            if recreate_app:
                if retag:
                    require(tag_from(python) == original, "Cannot restore the application image for replacement")
                process_start = sql("select pg_postmaster_start_time()::text")
                previous = first["app"]
                for revision in ("one", "two"):
                    docker("exec", previous, "touch", "/old-root-marker")
                    app_override["environment"] = {"DOCKAIR_UPDATE": revision}
                    override.write_text(json.dumps(overrides))
                    # Keep an independent client querying the seeded row inside the owner while Compose
                    # issues its stop/remove/rename/start requests through the Engine socket.
                    sql("create table if not exists rebuild_samples (value text, sampled_at timestamptz)")
                    sql("truncate rebuild_samples")
                    stop_file = "/tmp/dockair-sql-stop-" + revision
                    query = "insert into rebuild_samples select value, clock_timestamp() from compose_engine_proof"
                    poll = ('while ! test -e "$1"; do psql -Xq -v ON_ERROR_STOP=1 -U developer '
                            '-d workspace -c "$2"; sleep 0.5; done')
                    with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
                        sampler = pool.submit(docker, "exec", first["db"], "sh", "-ec", poll, "sh", stop_file,
                                              query, timeout=440)
                        try:
                            deadline = time.monotonic() + 15
                            while sql("select count(*)::text from rebuild_samples") == [["0"]]:
                                require(not sampler.done() and time.monotonic() < deadline, "SQL sampler did not start")
                                time.sleep(0.1)
                            compose("up", "-d", "--no-deps", "--pull", "never", "--force-recreate", "app", timeout=400)
                        finally:
                            docker("exec", first["db"], "touch", stop_file)
                        sampler.result()
                    current = services("running")
                    require(current["db"] == first["db"] and current["app"] != previous and namespace() == boot,
                            "Replacement did not preserve the database VM and replace only the app")
                    require(docker("container", "inspect", previous, check=False).returncode != 0,
                            "The retired app container remained visible")
                    if external_volume:
                        check_external_access(marker)
                    docker("exec", current["app"], "sh", "-ec",
                           'test ! -e /old-root-marker && test "$DOCKAIR_UPDATE" = "$1"', "sh", revision)
                    require(sql("select pg_postmaster_start_time()::text") == process_start and
                            sql("select value from compose_engine_proof") == [[marker]],
                            "PostgreSQL restarted or lost the seeded row during app replacement")
                    sample, = sql("select count(*)::text, min(value), max(value) from rebuild_samples")
                    require(int(sample[0]) >= 2 and sample[1:] == [marker, marker],
                            "Expected repeated successful reads of the seeded row during replacement")
                    db_samples.append(int(sample[0]))
                    updates.append(current["app"])
                    previous = current["app"]
            compose("down", timeout=240)
            after_down(keep_volume=True)
            require(not first_dir.exists() and (disk.stat().st_dev, disk.stat().st_ino) == disk_id,
                    "Down did not release the first generation and preserve its data volume")
            if retag:
                require(tag_from(python) == original, "Failed to restore the fixture reference for fresh up")
            compose("up", "-d", timeout=400)
            new = services("running")
            ready()
            require(set(new.values()).isdisjoint(first.values()) and network() != first_network and namespace() != boot,
                    "Down/up did not create fresh container, network and VM identities")
            require(witness.read_text().splitlines() == ["started"] * (3 + len(updates)), "Unexpected app start count")
            require(sql("select value from compose_engine_proof") == [[marker]], "The retained pgdata volume lost the row")
            if external_volume:
                require(compose("exec", "-T", "app", "cat", "/external-proof/marker").stdout.decode() == marker,
                        "New app did not see the original external volume data")
                check_external_access(marker + "-new")
            second_dir = generation_dir()
            compose("down", "--volumes", timeout=240)
            after_down(keep_volume=False)
            require(not second_dir.exists() and not disk.exists(), "Down with volumes retained private VM or volume disks")
            if external_volume:
                require(external_inspect() is not None and (external_path / "marker").read_text() == marker + "-new",
                        "Down with volumes removed or changed external volume data")
                remove_external()
            remove_alias()
            clean = True
        print(json.dumps({"project": project, "compose": compose_version, "images": images,
                          "created_ids": first, "new_ids": new, "create_deferred": True,
                          "shared_loopback_sql": True, "stop_start_stable": True, "gateway_restart_stable": True,
                          "named_volume_survived_new_vm": True, "down_volumes_clean": True,
                          **({"retag": retag_proof} if retag else {}),
                          **({"recreated_apps": updates, "database_boot": boot, "database_samples": db_samples,
                              "postgres_started_at": process_start[0][0]} if recreate_app else {}),
                          **({"external_volume_preserved": True, "mixed_access_vm_generations": 2} if external_volume else {})}))
    finally:
        if not clean:
            with serve(work, env, binary):
                try:
                    compose("down", "--volumes", "--remove-orphans", timeout=240)
                finally:
                    try:
                        remove_external()
                    finally:
                        remove_alias()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dockair", default=ROOT / "bin/dockair", type=Path, help="signed DockAir CLI")
    parser.add_argument("--retag", action="store_true",
                        help="move a fresh local Python alias to cached alpine:3.22 after create and verify start retains Python")
    parser.add_argument("--external-volume", action="store_true",
                        help="verify a separately created external local volume survives down --volumes")
    parser.add_argument("--recreate-app", action="store_true",
                        help="replace the running app twice while checking the original PostgreSQL process and data")
    options = parser.parse_args()
    binary = options.dockair.resolve(strict=True)
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", binary], check=True)
    os.umask(0o077)
    def terminate(signum, _frame):
        raise SystemExit(128 + signum)
    signal.signal(signal.SIGTERM, terminate)
    work = Path(tempfile.mkdtemp(prefix="da-cold-", dir="/private/tmp"))
    try:
        verify(work, binary, options.retag, options.external_volume, options.recreate_app)
    except BaseException:
        print("Private Compose diagnostics retained in", work, file=sys.stderr)
        raise
    shutil.rmtree(work)

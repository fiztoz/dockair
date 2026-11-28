"""Native assertions for an actual PostgreSQL image change on the running editor VM."""
import json
import os
import re
import select
import secrets
import subprocess
import time
from pathlib import Path


def prepare(model, checkout):
    model["volumes"] = {"pgdata": {}}
    db = model["services"]["db"]
    db["volumes"] = ["pgdata:/var/lib/postgresql/data"]
    app = model["services"]["app"]
    app["environment"] = {"PGUSER": "postgres", "PGDATABASE": "postgres", "PGHOST": "127.0.0.1",
                          "PGPASSWORD": db["environment"]["POSTGRES_PASSWORD"]}
    fixture = Path(__file__).resolve().parent / "checks/pgquery"
    build_env = dict(os.environ, GOOS="linux", GOARCH="arm64", CGO_ENABLED="0", GOWORK="off", GOTOOLCHAIN="local")
    subprocess.run(["go", "build", "-mod=readonly", "-buildvcs=false", "-trimpath", "-o", str(checkout / "pgquery"), "."],
                   cwd=fixture, env=build_env, check=True, timeout=120)


def upgrade(docker, run, env, model, compose, pod, work, editor_id, old_id):
    def check(ok, reason):
        if not ok:
            raise RuntimeError(reason)

    project = model["name"]
    db_name = project + "-db-1"

    def sql(query, *args):
        return json.loads(docker("exec", editor_id, "/workspace/pgquery", query, *args).stdout)

    def ready():
        deadline = time.monotonic() + 60
        last_error = None
        while time.monotonic() < deadline:
            try:
                return sql("select current_setting('server_version'),system_identifier::text "
                           "from pg_control_system()")[0]
            except RuntimeError as error:
                if "database query failed" not in str(error):
                    raise
                last_error = error
                time.sleep(0.3)
        raise RuntimeError("PostgreSQL did not accept a connection from the editor") from last_error

    def editor_identity():
        return docker("exec", editor_id, "sh", "-ec", "cat /proc/sys/kernel/random/boot_id; "
                      "readlink /proc/1/ns/pid; sed 's/^.*) //' /proc/1/stat | cut -d' ' -f20").stdout

    def binary(cid):
        return docker("exec", cid, "sha256sum", "/usr/local/bin/postgres").stdout.split()[0]

    def by_name():
        return docker("inspect", "--format", "{{.Id}}", db_name).stdout.decode().strip()

    def minor_version(version):
        match = re.match(r"^17\.(\d+)\b", version)
        check(match, "The live upgrade fixture requires two PostgreSQL 17.x images")
        return int(match[1])

    def apply():
        compose.write_text(json.dumps(model))
        return run([*pod, "up"], env, timeout=240)

    initial = editor_identity()
    version, cluster = ready()
    volume = work / "state/pods" / project / "volumes" / (project + "_pgdata.ext4")
    device_inode = (volume.stat().st_dev, volume.stat().st_ino)
    first_binary = binary(old_id)
    nonce = secrets.token_hex(20)
    sql("create table provider_proof (value text primary key)")
    sql("insert into provider_proof values ($1)", nonce)
    docker("exec", editor_id, "sh", "-ec", "test ! -e /dev/vda && test ! -e /dev/loop-control && test ! -e /tool/loop-manager")
    editor = subprocess.Popen(["docker", "exec", "-i", editor_id, "sh", "-c",
                               'while IFS= read -r line; do printf "%s\\n" "$line"; done'],
                              env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)

    def roundtrip():
        message = (secrets.token_hex(16) + "\n").encode()
        editor.stdin.write(message)
        editor.stdin.flush()
        check(select.select([editor.stdout], [], [], 12)[0] and editor.stdout.readline() == message,
              "An existing editor exec lost its live connection")

    model["services"]["db"]["image"] = "postgres:17-alpine"
    try:
        roundtrip()
        apply()
        roundtrip()
    finally:
        editor.stdin.close()
        try:
            editor.wait(timeout=10)
        finally:
            if editor.poll() is None:
                editor.kill()
                editor.wait(timeout=10)
            editor.stdout.close()
    new_version, new_cluster = ready()
    new_id = by_name()
    check(new_id != old_id and binary(new_id) != first_binary, "Provider image did not change")
    check(minor_version(new_version) > minor_version(version), "The second PostgreSQL image must be a newer 17.x release")
    check(cluster == new_cluster and sql("select value from provider_proof") == [[nonce]], "Cluster or row changed")
    check(device_inode == (volume.stat().st_dev, volume.stat().st_ino), "Provider volume was replaced")
    check(editor_identity() == initial, "The editor restarted during database replacement")
    check(subprocess.run(["docker", "inspect", old_id], env=env, capture_output=True, timeout=30).returncode != 0,
          "Old Docker ID resolved")
    apply()
    check(by_name() == new_id, "Repeating up replaced the new provider")
    # A bad entrypoint exercises the failed-start rollback without changing the database's data format.
    model["services"]["db"]["entrypoint"] = ["/intentionally-missing-dockair-test-program"]
    compose.write_text(json.dumps(model))
    failed = subprocess.run([*pod, "up"], env=env, capture_output=True, timeout=240)
    check(failed.returncode != 0, "A missing provider entrypoint was reported as successful")
    del model["services"]["db"]["entrypoint"]
    apply()
    check(by_name() == new_id and ready() == [new_version, new_cluster], "The previous provider did not recover")
    check(editor_identity() == initial and sql("select value from provider_proof") == [[nonce]],
          "Failed provider replacement damaged the editor or database")
    print(json.dumps({"provider_from": version, "provider_to": new_version, "same_editor": True,
                      "same_volume_and_cluster": True, "row_preserved": True, "failed_update_rolled_back": True}),
          flush=True)

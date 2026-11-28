#!/usr/bin/env python3
"""Verify first pod startup from an already-loaded ARM64 image with no ext4 snapshot.

Requires a running stock Apple Container, cached python:3.12-alpine and postgres:17.6-alpine,
and a locally built supervisor for offline use. The default invokes ordinary
`dockair compose pod up`. Pass --supervisor to select a specific signed executable.
"""
import argparse
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import secrets
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import time

from verify import PACKAGE, PYTHON_IMAGE, blob_path, cached_manifest, read_blob, require, sha, snapshot

ROOT = PACKAGE.parents[1]
CLI = ROOT / "bin/dockair"
STORE = Path.home() / "Library/Application Support/com.apple.container"
DATABASE = "docker.io/library/postgres:17.6-alpine"
OCI = "application/vnd.oci.image."
TOKEN = "DOCKAIR_FIRST_UP_PROOF"
MARKER = "dockair-first-up-proof"


def encoded(value):
    return json.dumps(value, separators=(",", ":")).encode()


def entry(archive, name, data):
    header = tarfile.TarInfo(name)
    header.size = len(data)
    archive.addfile(header, io.BytesIO(data))


def image_archive(archive, refs, key, nonce):
    _, root = cached_manifest(STORE, refs, PYTHON_IMAGE)
    cfg = read_blob(STORE, root["config"])
    require((cfg["os"], cfg["architecture"]) == ("linux", "arm64"), "Expected local Linux ARM64 Python")
    old_layers = list(root["layers"])
    new_blobs = {}

    def descriptor(kind, payload):
        digest = "sha256:" + sha(payload)
        new_blobs[digest] = payload
        return {"mediaType": OCI + kind, "size": len(payload), "digest": digest}

    # A distinct root file proves the right OCI layers were unpacked. Changing the
    # config alone could let an accidental clone of the old Python root pass.
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w") as tar:
        entry(tar, MARKER, nonce.encode())
    layer = raw.getvalue()
    cfg["rootfs"]["diff_ids"].append("sha256:" + sha(layer))
    cfg.setdefault("history", []).append({"created_by": "DockAir first pod startup check"})
    env = cfg["config"].get("Env") or []
    cfg["config"]["Env"] = [v for v in env if not v.startswith(TOKEN + "=")] + [TOKEN + "=" + nonce]
    manifest = {"schemaVersion": 2, "mediaType": OCI + "manifest.v1+json",
                "config": descriptor("config.v1+json", encoded(cfg)),
                "layers": old_layers + [descriptor("layer.v1.tar+gzip", gzip.compress(layer, mtime=0))]}
    child = descriptor("manifest.v1+json", encoded(manifest))
    child["platform"] = {"architecture": "arm64", "os": "linux"}
    index = descriptor("index.v1+json", encoded({"schemaVersion": 2, "mediaType": OCI + "index.v1+json",
                                                 "manifests": [child]}))
    index["annotations"] = {k: key for k in ("com.apple.containerization.image.name", "io.containerd.image.name",
                                             "org.opencontainers.image.ref.name")}
    with tarfile.open(archive, "x:") as tar:
        entry(tar, "oci-layout", encoded({"imageLayoutVersion": "1.0.0"}))
        entry(tar, "index.json", encoded({"schemaVersion": 2, "manifests": [index]}))
        for digest, data in new_blobs.items():
            entry(tar, "blobs/sha256/" + digest[7:], data)
        for layer in old_layers:
            digest = layer["digest"]
            path = blob_path(STORE, layer)
            with path.open("rb") as src:
                actual = hashlib.sha256()
                for block in iter(lambda: src.read(1 << 20), b""):
                    actual.update(block)
                require(src.tell() == layer["size"] and actual.hexdigest() == digest[7:], "Cached Python layer changed")
                src.seek(0)
                info = tarfile.TarInfo("blobs/sha256/" + digest[7:])
                info.size = layer["size"]
                tar.addfile(info, src)
    return index["digest"], child["digest"]


def identity(path):
    info = path.lstat()
    return info.st_dev, info.st_ino


def snapshot_files(folder):
    require(folder.resolve() == folder and set(os.listdir(folder)) == {"snapshot", "snapshot-info"},
            "Unexpected first-start snapshot directory")
    files = {name: (folder / name).lstat() for name in ("snapshot", "snapshot-info")}
    require(all(stat.S_ISREG(f.st_mode) and f.st_uid == os.getuid() and f.st_nlink == 1 for f in files.values()),
            "Unexpected first-start snapshot file ownership")
    metadata = json.loads((folder / "snapshot-info").read_bytes())
    require(metadata["source"] == str(folder / "snapshot") and metadata["type"]["block"]["format"] == "ext4",
            "Fixture snapshot metadata changed")
    return {name: (item.st_dev, item.st_ino) for name, item in files.items()} | {"directory": identity(folder)}


def remove_snapshot(folder, sealed):
    # Resolve each file against the verified directory descriptor even if the path moves.
    directory = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        handle = os.fstat(directory)
        require((handle.st_dev, handle.st_ino) == sealed["directory"], "Snapshot directory was replaced")
        for name in ("snapshot", "snapshot-info"):
            info = os.stat(name, dir_fd=directory, follow_symlinks=False)
            require((info.st_dev, info.st_ino) == sealed[name], "Snapshot file was replaced")
            os.unlink(name, dir_fd=directory)
        require(identity(folder) == sealed["directory"], "Snapshot directory moved")
        folder.rmdir()
    finally:
        os.close(directory)


def verify(work, supervisor):
    tag = secrets.token_hex(16)
    project = "pod-first-" + tag
    key = "docker.io/library/" + project + ":local"
    plugins = work / "docker-config/cli-plugins"
    plugins.mkdir(mode=0o700, parents=True)
    (plugins / "docker-compose").symlink_to(shutil.which("docker-compose"))
    (plugins.parent / "config.json").write_text('{"auths":{"dockair.invalid":{}}}')
    env = {k: os.environ[k] for k in ("PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG") if k in os.environ}
    env.update(DOCKAIR_HOME=str(work / "state"), DOCKER_CONFIG=str(plugins.parent),
               DOCKER_HOST="unix://" + str(work / "docker.sock"), DOCKAIR_POD_HOST=str(PACKAGE / "host.py"),
               DOCKAIR_DEFAULT_NETWORK_ANCHOR="0", PYTHONDONTWRITEBYTECODE="1")

    def run(args, check=True, timeout=180):
        result = subprocess.run(args, env=env, cwd=work, capture_output=True, stdin=subprocess.DEVNULL, timeout=timeout)
        if check and result.returncode:
            raise RuntimeError(f"{Path(args[0]).name} {args[1]} failed ({result.returncode}): " +
                               result.stderr.decode(errors="replace")[-1200:])
        return result

    def inventory():
        def rows(*args):
            return json.loads(run(["container", *args, "--format", "json"]).stdout)
        return (sorted((r["id"], r["status"]["state"] if isinstance(r["status"], dict) else r["status"])
                       for r in rows("list", "--all")), sorted(r["id"] for r in rows("network", "list")),
                sorted(r.get("id") or r["name"] for r in rows("volume", "list")),
                sorted((r["configuration"]["name"], r["configuration"]["descriptor"]["digest"]) for r in rows("image", "list")))

    def refs():
        return json.loads((STORE / "state.json").read_bytes())

    baseline = inventory()
    original = refs()
    require(key not in original, "Temporary reference already exists")
    snapshot(STORE, original, DATABASE)
    snapshots = STORE / "snapshots"
    existing = {p.name: identity(p) for p in snapshots.iterdir()}
    archive = work / "editor.tar"
    root, manifest = image_archive(archive, original, key, tag)
    folder = snapshots / manifest[7:]
    require(not os.path.lexists(folder), "Generated manifest already has a snapshot")
    compose = work / "compose.yaml"
    compose.write_bytes(encoded({"services": {
        "db": {"image": DATABASE, "environment": {"POSTGRES_HOST_AUTH_METHOD": "trust"}},
        "editor": {"image": key, "network_mode": "service:db", "command": ["sleep", "infinity"],
                   "environment": {"PGHOST": "127.0.0.1", "PYTHONPATH": "/client", "PYTHONDONTWRITEBYTECODE": "1"},
                   "volumes": [str(ROOT / "examples/compose-stack/bootstrap") + ":/client:ro"]}}}))
    pod = [CLI, "compose", "-p", project, "-f", compose, "pod"]
    gateway = ["--data-dir", work / "state", "--socket", work / "docker.sock"]
    owned = False
    observed = None
    run([CLI, "start", *gateway])
    try:
        require(key not in refs(), "Temporary reference appeared before import")
        owned = True
        # Apple's CLI eagerly unpacks after import. The Docker API load used by
        # developers and Buildx imports the image content without that extra step.
        run(["docker", "image", "load", "--input", archive])
        require(refs()[key]["digest"] == root, "Docker import changed the fixture OCI index")
        require(not os.path.lexists(folder), "Docker image load pre-created its snapshot")
        override = ["--supervisor", supervisor] if supervisor is not None else []
        run([*pod, "up", *override], timeout=300)
        observed = snapshot_files(folder)
        disk, actual = snapshot(STORE, refs(), key)
        require(actual == manifest and disk == folder / "snapshot", "Pod startup prepared the wrong manifest")
        proof = ("import os,pathlib,json;from stackdb import connect_postgres\n"
                 "with connect_postgres(timeout=2) as db: "
                 "print(json.dumps([os.environ['" + TOKEN + "'],pathlib.Path('/" + MARKER + "').read_text(),"
                 "db.execute('select current_database(),host(inet_client_addr()),6*7')]))")
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline:
            response = run([*pod, "exec", "editor", "python", "-c", proof], check=False)
            if response.returncode == 0:
                require(json.loads(response.stdout) == [tag, tag, [["postgres", "127.0.0.1", "42"]]],
                        "Editor filesystem, image environment or PostgreSQL result differs")
                break
            time.sleep(0.25)
        else:
            raise RuntimeError("Pod editor could not query PostgreSQL: " + response.stderr.decode(errors="replace")[-800:])
    finally:
        try:
            state = work / "state/pods" / project
            if (state / "owner.json").is_file():
                require(json.loads((state / "owner.json").read_bytes()) == {"schema": 1, "id": project}, "Pod owner changed")
                run([*pod, "down", "--volumes"])
                require(not (state / "state.json").exists(), "Pod generation survived down")
            current = refs()
            if owned and key in current:
                require(current[key]["digest"] == root, "Refusing to delete a changed temporary image")
                if os.path.lexists(folder):
                    # The stock CLI lacks per-image snapshot deletion. Its image delete
                    # performs global garbage collection. Limit cleanup to the two files
                    # of this never-before-existing manifest, after its VM releases them.
                    require({k: v for k, v in current.items() if k != key} == original, "Image references changed")
                    disk, actual = snapshot(STORE, current, key)
                    require(actual == manifest and disk == folder / "snapshot", "Snapshot belongs to another image")
                    sealed = snapshot_files(folder)
                    require(observed is None or observed == sealed, "Temporary snapshot identity changed")
                    remove_snapshot(folder, sealed)
                run(["docker", "image", "rm", "--no-prune", key])
                require(key not in refs(), "Temporary image is still registered")
        finally:
            run([CLI, "stop", *gateway])
            require(inventory() == baseline, "Native image, container, network or volume inventory changed")
            require({p.name: identity(p) for p in snapshots.iterdir()} == existing, "Snapshot inventory changed")
    print(json.dumps({"manifest": manifest, "snapshot_absent_after_load": True, "first_pod_up_unpacked": True,
                      "editor_layer_and_env": True, "postgres_loopback_result": 42, "inventory_restored": True}))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--supervisor", type=Path, help="Override the default signed PodSupervisor executable")
    args = parser.parse_args()
    os.umask(0o077)
    work = Path(tempfile.mkdtemp(prefix="da-first-pod-", dir="/private/tmp"))
    try:
        verify(work, args.supervisor.resolve(strict=True) if args.supervisor else None)
    except BaseException:
        print("First-start diagnostics retained in", work, file=sys.stderr)
        raise
    shutil.rmtree(work)

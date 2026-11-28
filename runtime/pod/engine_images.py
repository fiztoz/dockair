"""Private copy-on-write image pins for Docker's create-before-start container lifecycle."""
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re

from host import MAX_MESSAGE, identify, load, name, private_dir, private_file, reference, selected_image, selected_manifest
from verify import blob_path, clone, require


def owner(state, service, container, image, image_id):
    require(state.parent.name == "pods" and state.is_absolute(), "Expected a gateway project directory")
    require(isinstance(container, str) and re.fullmatch(r"[a-f0-9]{64}", container), "Invalid Docker container ID")
    require(isinstance(image_id, str) and re.fullmatch(r"sha256:[a-f0-9]{64}", image_id), "Invalid Docker image ID")
    return {"schema": 1, "project": name(state.name), "service": name(service), "id": container,
            "image": reference(image), "imageID": image_id}


@contextmanager
def cache_lock(state, *, create=False, shared=False):
    home = private_dir(state.parent.parent)
    parent = home / "engine-images"
    base = parent / name(state.name)
    for directory in (parent, base):
        if create:
            directory.mkdir(mode=0o700, exist_ok=True)
        try:
            private_dir(directory)
        except FileNotFoundError:
            yield None
            return
    fd = os.open(base, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_SH if shared else fcntl.LOCK_EX)
        require(identify(base) == [os.fstat(fd).st_dev, os.fstat(fd).st_ino], "Image cache directory changed")
        yield base
    finally:
        os.close(fd)


def sync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def write_record(path, value):
    scratch = path.with_suffix(".tmp")
    data = json.dumps(value, separators=(",", ":"), ensure_ascii=True).encode("ascii")
    require(len(data) <= MAX_MESSAGE, "Pinned OCI metadata exceeds the project record limit")
    with scratch.open("xb") as stream:
        os.fchmod(stream.fileno(), 0o600)
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(scratch, path)


def disk_identity(path):
    private_file(path)
    info = path.lstat()
    return [info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns]


def verified_document(text, digest, size=None):
    require(isinstance(text, str), "Invalid pinned OCI document")
    raw = text.encode("utf-8")
    require((size is None or len(raw) == size) and "sha256:" + hashlib.sha256(raw).hexdigest() == digest,
            "Pinned OCI metadata digest or size changed")
    document = json.loads(raw)
    require(isinstance(document, dict), "Invalid pinned OCI object")
    return document


def read_pin(path, expected):
    private_dir(path)
    require(load(path / "owner.json") == dict(expected, directory=identify(path)), "Image pin ownership changed")
    require(set(os.listdir(path)) == {"root.ext4", "owner.json", "metadata.json"}, "Unexpected files in image pin")
    data = load(path / "metadata.json")
    disk = path / "root.ext4"
    require(disk_identity(disk) == data["disk"] and (disk.lstat().st_mode & 0o777) == 0o400, "Pinned image disk changed")
    digest = expected["imageID"]
    manifest = verified_document(data["root"], digest)
    if "manifests" in manifest:
        children = [m for m in manifest["manifests"] if m.get("platform", {}).get("os") == "linux"
                    and m["platform"].get("architecture") == "arm64"]
        require(len(children) == 1, "Expected a single pinned Linux ARM64 manifest")
        digest = children[0]["digest"]
        manifest = verified_document(data["child"], digest, children[0]["size"])
    config = verified_document(data["config"], manifest["config"]["digest"], manifest["config"]["size"])
    require(config.get("os") == "linux" and config.get("architecture") == "arm64", "Unexpected pinned image platform")
    return disk, digest, config.get("config", {})


def remove_stage(path, expected):
    # This directory is unreachable to start. Only the fixed files of our staging/retirement transaction may be removed.
    private_dir(path)
    files = set(os.listdir(path))
    allowed = {"owner.tmp", "owner.json", "root.ext4", "metadata.tmp", "metadata.json"}
    require(files <= allowed, "Unexpected files in image pin transaction")
    if "owner.json" in files:
        require(load(path / "owner.json") == dict(expected, directory=identify(path)), "Image pin ownership changed")
    else:
        require(files <= {"owner.tmp"}, "Image pin transaction lost its owner")
    for item in files:
        private_file(path / item)
    if "metadata.json" in files and "root.ext4" in files:
        require(disk_identity(path / "root.ext4") == load(path / "metadata.json")["disk"], "Pinned image disk changed")
    # Remove the owner last, so an interrupted retirement can resume under the same identity.
    for item in ("root.ext4", "metadata.json", "metadata.tmp", "owner.tmp", "owner.json"):
        if item in files:
            (path / item).unlink()
    path.rmdir()
    sync_dir(path.parent)


def prepare(state, store, expected):
    with cache_lock(state, create=True) as base:
        container = expected["id"]
        path, staging, deleting = base / container, base / (".prepare-" + container), base / (".remove-" + container)
        require(not os.path.lexists(deleting), "Image pin is being removed")
        if os.path.lexists(path):
            return read_pin(path, expected)
        if os.path.lexists(staging):
            # A killed prepare might already have durably cloned the exact root. A retry can publish it after a retag.
            if (staging / "metadata.json").exists():
                read_pin(staging, expected)
                staging.rename(path)
                sync_dir(base)
                return read_pin(path, expected)
            remove_stage(staging, expected)
        refs = json.loads((store / "state.json").read_bytes())
        alias, child_digest, manifest = selected_manifest(store, refs, expected["image"])
        require(refs[alias]["digest"] == expected["imageID"], "Image reference changed since Docker container creation")
        disk, selected, _ = selected_image(store, refs, expected["image"])
        require(selected == child_digest, "Selected image manifest changed")
        root_data = blob_path(store, refs[alias]).read_bytes().decode("utf-8")
        root = verified_document(root_data, expected["imageID"], refs[alias]["size"])
        child = next((m for m in root.get("manifests", []) if m["digest"] == child_digest), None)
        metadata = {"root": root_data, "config": blob_path(store, manifest["config"]).read_bytes().decode("utf-8")}
        if child:
            metadata["child"] = blob_path(store, child).read_bytes().decode("utf-8")
        staging.mkdir(mode=0o700)
        try:
            write_record(staging / "owner.json", dict(expected, directory=identify(staging)))
            destination = staging / "root.ext4"
            before = disk.stat()
            clone(disk, destination)
            after = disk.stat()
            require((before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns) ==
                    (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns), "Apple image snapshot changed during cloning")
            destination.chmod(0o400)
            with destination.open("rb") as stream:
                os.fsync(stream.fileno())
            metadata["disk"] = disk_identity(destination)
            write_record(staging / "metadata.json", metadata)
            read_pin(staging, expected)
            sync_dir(staging)
            staging.rename(path)
            sync_dir(base)
        finally:
            if os.path.lexists(staging):
                remove_stage(staging, expected)
        return read_pin(path, expected)


def release(state, expected):
    with cache_lock(state) as base:
        if base is None:
            return
        container = expected["id"]
        path, staging, deleting = base / container, base / (".prepare-" + container), base / (".remove-" + container)
        if os.path.lexists(staging):
            remove_stage(staging, expected)
        if os.path.lexists(path):
            read_pin(path, expected)
            require(not os.path.lexists(deleting), "Image pin retirement collision")
            path.rename(deleting)
            sync_dir(base)
        if os.path.lexists(deleting):
            remove_stage(deleting, expected)


def command(args):
    state = args.state_dir
    expected = owner(state, args.service, args.engine_id, args.image, args.image_id)
    if args.action == "prepare-engine-image":
        _, manifest, _ = prepare(state, args.store.resolve(strict=True), expected)
        return {"imageID": expected["imageID"], "manifest": manifest}
    release(state, expected)
    return {}

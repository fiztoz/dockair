#!/usr/bin/env python3
"""Manage opt-in Compose LinuxPods and their project-owned resources on macOS."""
import argparse
import base64
from contextlib import ExitStack, contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time

sys.dont_write_bytecode = True
from packaged_assets import packaged, runtime_binary, verify_bundle

if packaged():
    try:
        # Hash the Python modules and pins before importing the rest of the
        # bundle. The much larger executables are hashed when selected for use.
        verify_bundle(Path(__file__).resolve().parent, include_binaries=False)
    except (ValueError, OSError) as error:
        sys.exit("dockair pod: " + str(error))

from verify import PACKAGE, MissingSnapshot, blob_path, cached_manifest, cached_snapshot, clone, image_defaults, require

MAX_MESSAGE = 8 * 1024 * 1024
RUN_ROOT = Path("/private/tmp")
NETWORK_RUN_ROOT = Path("/private/var/tmp")
STOCK_STORE = Path.home() / "Library/Application Support/com.apple.container"
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\Z")


def name(value):
    require(isinstance(value, str) and NAME.fullmatch(value), "Invalid pod, service or volume name")
    return value


def guest_path(value):
    require(isinstance(value, str) and value.startswith("/") and "\0" not in value
            and (value == "/" or all(p and p not in (".", "..") for p in value[1:].split("/"))),
            "Expected an absolute, normalized guest path")
    return value


def mount_order_key(destination):
    return (destination.count("/"), destination)


def identify(path):
    info = path.lstat()
    return [info.st_dev, info.st_ino]


def private_dir(path):
    info = path.lstat()
    require(stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid() and info.st_mode & 0o077 == 0,
            "Expected a private directory owned by this user: " + str(path))
    return path


def private_file(path):
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and info.st_nlink == 1
            and info.st_mode & 0o077 == 0, "Unexpected private file: " + str(path))


def load(path):
    private_file(path)
    with path.open("rb") as f:
        data = f.read(MAX_MESSAGE + 1)
    require(len(data) <= MAX_MESSAGE, "State or configuration exceeds size limit")
    return json.loads(data)


def save(path, value):
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".writing-", delete=False) as stage:
        try:
            stage.write(json.dumps(value, separators=(",", ":")).encode())
            stage.flush()
            os.fsync(stage.fileno())
            os.replace(stage.name, path)
        finally:
            Path(stage.name).unlink(missing_ok=True)


def lockfd(path):
    fd = os.open(path, os.O_NOFOLLOW | os.O_RDWR | os.O_CREAT, 0o600)
    info = os.fstat(fd)
    if not (stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and info.st_nlink == 1 and info.st_mode & 0o077 == 0):
        os.close(fd)
        raise ValueError("Unexpected project lock")
    return fd


def take_lease(state, shared=False):
    fd = lockfd(state / "worker.lock")
    try:
        fcntl.flock(fd, (fcntl.LOCK_SH if shared else fcntl.LOCK_EX) | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(fd)
        return None
    return fd


@contextmanager
def project_lock(state, create=False, shared=False):
    require(state.is_absolute(), "--state-dir must be absolute")
    if create:
        state.mkdir(mode=0o700, parents=True, exist_ok=True)
    private_dir(state)
    writer = None
    try:
        if not shared:
            writer = lockfd(state / "action.lock")
            fcntl.flock(writer, fcntl.LOCK_EX)
        fd = lockfd(state / "project.lock")
        try:
            fcntl.flock(fd, fcntl.LOCK_SH if shared else fcntl.LOCK_EX)
            yield fd
        finally:
            os.close(fd)
    finally:
        if writer is not None:
            os.close(writer)


def generation(state, record):
    path = Path(record["directory"])
    parent = NETWORK_RUN_ROOT if record.get("projectNetworking") is True else RUN_ROOT
    require(path.parent == parent and path.name == "da-pod-" + record["generation"]
            and re.fullmatch(r"[0-9a-f]{24}", record["generation"]), "Invalid pod generation")
    private_dir(path)
    require(identify(path) == record["directoryID"], "Pod generation directory identity changed")
    owner = path / "owner.json"
    if not record.get("removing") or os.path.lexists(owner):
        require(load(owner) == {"state": str(state), "generation": record["generation"]},
                "Pod generation ownership changed")
    return path


def remove_generation(state, record):
    # Caller holds both project and worker locks; a live worker can never lose its mounted disks here.
    statefile = state / "state.json"
    if not record.get("removing") or os.path.lexists(record["directory"]):
        path = generation(state, record)
        save(statefile, dict(record, removing=True))
        shutil.rmtree(path)
    statefile.unlink()


def control_socket(path):
    control = path / "control.sock"
    info = control.lstat()
    require(stat.S_ISSOCK(info.st_mode) and info.st_uid == os.getuid() and info.st_mode & 0o077 == 0,
            "Unexpected pod control socket")
    return control


class SupervisorRejected(ValueError):
    """A complete supervisor reply explicitly rejected this request."""


def contact(path, message, timeout=30):
    control = control_socket(path)
    payload = json.dumps(message).encode() + b"\n"
    require(len(payload) <= MAX_MESSAGE, "Pod request is too large")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as channel:
        channel.settimeout(timeout)
        channel.connect(str(control))
        channel.sendall(payload)
        with channel.makefile("rb") as reader:
            line = reader.readline(MAX_MESSAGE + 1)
    require(len(line) <= MAX_MESSAGE and line.endswith(b"\n"), "Incomplete or oversized response from pod supervisor")
    response = json.loads(line)
    require(isinstance(response, dict), "Invalid response from pod supervisor")
    if message["op"] != "exec" or "stdoutBase64" not in response:
        if response.get("ok") is False:
            raise SupervisorRejected(response.get("error") or "Pod supervisor rejected the request")
        require(response.get("ok") is True, "Missing result from pod supervisor")
    return response


def reference(raw):
    require(isinstance(raw, str) and raw and not re.search(r"[\s\x00]", raw), "Invalid image reference")
    repository, sep, pin = raw.partition("@")
    if sep:
        require(re.fullmatch(r"sha256:[0-9a-f]{64}", pin), "Unsupported image digest")
    parts = repository.split("/")
    require(all(p and p not in (".", "..") for p in parts), "Invalid image repository")
    if len(parts) == 1 or not ("." in parts[0] or ":" in parts[0] or parts[0] == "localhost"):
        parts.insert(0, "docker.io")
    if parts[0] in ("index.docker.io", "registry-1.docker.io"):
        parts[0] = "docker.io"
    if parts[0] == "docker.io" and len(parts) == 2:
        parts.insert(1, "library")
    repo = "/".join(parts)
    if ":" not in parts[-1] and not sep:
        repo += ":latest"
    return repo + (sep + pin if sep else "")


def selected_manifest(store, refs, key):
    repo, sep, pin = key.partition("@")
    if key in refs:
        digest, manifest = cached_manifest(store, refs, key)
        require(not sep or pin in (refs[key]["digest"], digest), "Cached image does not match requested digest: " + key)
        return key, digest, manifest
    if sep:
        # A local alias of the same repository may pin its index or its selected manifest.
        for alias, root in refs.items():
            if "@" in alias:
                continue
            prefix, slash, leaf = alias.rpartition("/")
            repo_name = prefix + slash + leaf.partition(":")[0]
            if repo not in (alias, repo_name):
                continue
            digest, manifest = cached_manifest(store, refs, alias)
            if pin in (root["digest"], digest):
                return alias, digest, manifest
    raise ValueError("Prepare the requested linux/arm64 image in the local Apple Container store first: " + key)


def selected_image(store, refs, raw):
    alias, digest, manifest = selected_manifest(store, refs, reference(raw))
    defaults = image_defaults(store, manifest, alias)
    try:
        disk = cached_snapshot(store, digest, alias)
    except MissingSnapshot as missing:
        cli = os.environ.get("DOCKAIR_POD_DOCKAIR") or (str(PACKAGE.parent / "dockair") if packaged() else None)
        if store != STOCK_STORE or not cli or not os.path.isabs(cli):
            raise ValueError(f"{missing}. Prepare the snapshot before using a custom store or standalone host") from missing
        # Apple's image service resolves a platform through its root index, including for single-platform imports.
        require(refs[alias]["digest"] != digest,
                f"{missing}. Apple Container needs a local image index to unpack a bare manifest")
        # Apple's unpacker opens its local layer archives by digest. Verify their bytes before publishing a new root.
        for layer in manifest["layers"]:
            path = blob_path(store, layer)
            checksum = hashlib.sha256()
            with path.open("rb") as stream:
                require(os.fstat(stream.fileno()).st_size == layer["size"], f"corrupt cached OCI layer {path.name}")
                for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                    checksum.update(chunk)
            require(checksum.hexdigest() == path.name, f"corrupt cached OCI layer {path.name}")
        subprocess.run([cli, "pod-unpack-image", "--store", str(store), "--reference", alias, "--root-digest", refs[alias]["digest"],
                        "--manifest-digest", digest], check=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)
        current = json.loads((store / "state.json").read_bytes())
        require(current.get(alias) == refs[alias], "Local image reference changed during unpack: " + alias)
        disk = cached_snapshot(store, digest, alias)
    return disk, digest, defaults


def strings(items, field):
    require(isinstance(items, list) and all(isinstance(s, str) and "\0" not in s for s in items),
            "Expected a string array for " + field)
    return items


def process_config(member, image):
    entry = member.get("entrypoint")
    command = member.get("command")
    inherited = entry is None
    args = strings((image.get("Entrypoint") or []) if inherited else entry, "entrypoint")
    if command is None:
        command = (image.get("Cmd") or []) if inherited else []
    args = args + strings(command, "command")
    require(args and args[0], "Image and service must specify a command")
    env = {}
    for item in strings(image.get("Env") or [], "image environment"):
        key, _, val = item.partition("=")
        env[key] = val
    override = member.get("environment", {})
    require(isinstance(override, dict), "Expected a service environment map")
    # Compose environment is a mapping. Independent CLI processes can serialize
    # the same keys in a different order; up must recognize the running pod.
    for key, val in sorted(override.items()):
        require(key and "=" not in key and "\0" not in key and (val is None or isinstance(val, str) and "\0" not in val),
                "Invalid service environment entry")
        if val is None:
            env.pop(key, None)
        else:
            env[key] = val
    user = member.get("user") or image.get("User") or "0:0"
    require(isinstance(user, str) and "\0" not in user, "Invalid service user")
    restart = member.get("restart", "no")
    require(restart in ("no", "unless-stopped"), "Unsupported pod restart policy")
    return {"command": args, "environment": [k + "=" + v for k, v in env.items()], "user": user, "uid": 0, "gid": 0,
            "workingDir": guest_path(member.get("workingDir") or image.get("WorkingDir") or "/"), "restart": restart}


def external_volume_directory(home, volume, expected):
    require(isinstance(expected, list) and len(expected) == 2 and all(type(n) is int for n in expected),
            "Invalid external volume identity")
    base = private_dir(private_dir(home) / "volumes")
    path = private_dir(base / name(volume)) / "_data"
    info = path.lstat()
    require(stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid() and [info.st_dev, info.st_ino] == expected,
            "External volume backing was replaced: " + volume)
    record = home / "state.json"
    private_file(record)
    with record.open("rb") as stream:
        receipt = json.load(stream).get("Volumes", {}).get(volume)
    require(isinstance(receipt, dict) and receipt.get("Name") == volume and receipt.get("Driver") == "local"
            and receipt.get("Scope") == "local"
            and receipt.get("Options") in ({}, {"type": "directory"}), "Missing local directory volume: " + volume)
    recorded = Path(receipt["Mountpoint"])
    require(recorded.is_absolute() and recorded.parts[-3:] == ("volumes", volume, "_data")
            and recorded.resolve(strict=True) == path, "External volume receipt points to different storage")
    return path


def running_engine_resources(spec, state):
    # An upgraded host must resolve a live project's plan against the VM it
    # actually booted. CPU/memory are part of the topology fingerprint.
    if "engineContainerIDs" not in spec or "memoryMiB" in spec or not (state / "state.json").exists():
        return spec
    with project_lock(state, shared=True):
        if not (state / "state.json").exists():
            return spec
        lease = take_lease(state, shared=True)
        if lease is not None:
            os.close(lease)
            return spec
        path = generation(state, load(state / "state.json"))
        boot = load(path / "config.json")
        require(boot["id"] == spec["id"], "Live VM belongs to another project")
        return dict(spec, memoryMiB=boot["memoryMiB"])


def resolve(spec, store, pin_base=None):
    require(isinstance(spec, dict) and set(spec) <= {"id", "cpus", "memoryMiB", "members", "projectNetworks",
            "projectNetworkKeys", "engineContainerIDs", "engineNetworkIDs"}, "Unknown pod settings")
    project = name(spec["id"])
    cpus = spec.get("cpus", 2)
    mem = spec.get("memoryMiB", 2048 if "engineContainerIDs" in spec else 1024)
    available = int(subprocess.check_output(["/usr/sbin/sysctl", "-n", "hw.memsize"], text=True)) >> 20
    require(type(cpus) is int and 1 <= cpus <= (os.cpu_count() or 1)
            and type(mem) is int and 256 <= mem <= available, "Invalid pod CPU or memory limits")
    service_specs = spec["members"]
    networks = spec.get("projectNetworks")
    if networks is None:
        require(isinstance(service_specs, list) and len(service_specs) == 2, "Exactly two ordered services are supported")
    else:
        from project_network import validate_network_names
        require(isinstance(networks, list) and networks and all(isinstance(n, str)
                and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,254}", n) for n in networks),
                "Expected project network names")
        validate_network_names(networks)
        require(isinstance(service_specs, list) and service_specs, "Expected project services")
    refs = json.loads((store / "state.json").read_bytes())
    sdk = next(p["state"]["version"] for p in json.loads((PACKAGE / "Package.resolved").read_bytes())["pins"]
               if p["identity"] == "containerization")
    init, init_digest, _ = selected_image(store, refs, "ghcr.io/apple/containerization/vminit:" + sdk)
    kernel_dir = store / "kernels"
    kernel = (kernel_dir / "default.kernel-arm64").resolve(strict=True)
    require(kernel.is_file() and kernel.parent == kernel_dir, "Invalid default kernel")
    members, roots, pins, bindings, volumes = [], {}, {"init": init_digest}, [], set()
    image_metadata = {}
    for source in service_specs:
        network_keys = {"namespaceOwner", "networkAttachments", "ports", "initProcess"} if networks is not None else set()
        if "engineContainerIDs" in spec:
            network_keys.add("stopSignal")
            network_keys.update(("sysPtrace", "seccompUnconfined"))
        require(isinstance(source, dict) and set(source) <= network_keys | {"name", "image", "user", "workingDir", "command", "entrypoint",
                "environment", "mounts", "restart", "labels", "workspaceLabels", "configHash"}, "Unknown pod service settings")
        require(all(source[key] is True for key in ("sysPtrace", "seccompUnconfined") if key in source),
                "Debugger options must be explicit Engine member grants")
        key = name(source["name"])
        require(key not in roots, "Duplicate service")
        identity = spec.get("engineContainerIDs", {}).get(key, {})
        if identity.get("pinned") is True:
            from engine_images import owner, read_pin
            require(pin_base is not None and pin_base.name == project, "Missing Docker container image pin cache")
            expected = owner(pin_base.parent.parent / "pods" / project, key, identity["id"], source["image"], identity["imageID"])
            disk, pins["service:" + key], defaults = read_pin(pin_base / expected["id"], expected)
            image_id = expected["imageID"]
        else:
            require("pinned" not in identity, "Invalid Docker container image pin marker")
            disk, pins["service:" + key], defaults = selected_image(store, refs, source["image"])
            image_id = refs.get(reference(source["image"]), {}).get("digest", pins["service:" + key])
            if "engineContainerIDs" in spec:
                alias, _, _ = selected_manifest(store, refs, reference(source["image"]))
                image_id = refs[alias]["digest"]
                require(image_id == identity.get("imageID"), "Image reference changed since Docker container creation for " + key)
        roots[key] = disk
        member = dict(process_config(source, defaults), name=key, mounts=[])
        for field in network_keys.intersection(source):
            member[field] = source[field]
        labels = source.get("labels", {})
        require(isinstance(labels, dict) and all(isinstance(k, str) and k and isinstance(v, str)
                for k, v in labels.items()), "Invalid service labels")
        if labels:
            member["labels"] = labels
        entry = source.get("entrypoint")
        if entry is None:
            entry = defaults.get("Entrypoint") or []
        workspace_labels = source.get("workspaceLabels", {})
        require(isinstance(workspace_labels, dict) and all(k in ("devcontainer.local_folder", "devcontainer.config_file")
                and isinstance(v, str) and os.path.isabs(v) for k, v in workspace_labels.items()), "Invalid workspace labels")
        image_metadata[key] = {"image": source["image"], "entrypoint": entry,
                               "imageID": image_id,
                               "labels": {**(defaults.get("Labels") or {}), **workspace_labels, **labels},
                               "exposedPorts": sorted((defaults.get("ExposedPorts") or {}).keys())}
        if "configHash" in source:
            require(re.fullmatch(r"[0-9a-f]{64}", source["configHash"]), "Invalid Compose service hash")
            image_metadata[key]["configHash"] = source["configHash"]
        seen_targets = set()
        for mount in source.get("mounts", []):
            require(isinstance(mount, dict) and set(mount) <= {"type", "source", "destination", "readOnly", "noCopy", "externalDirectory"},
                    "Unknown mount fields")
            dest = guest_path(mount["destination"])
            require(dest != "/" and dest not in seen_targets, "Duplicate pod mount target")
            seen_targets.add(dest)
            ro = mount.get("readOnly", False)
            require(type(ro) is bool and type(mount.get("noCopy", False)) is bool, "Invalid mount options")
            if "externalDirectory" in mount:
                require(mount["type"] == "volume" and identity.get("pinned") is True and pin_base is not None,
                        "External volumes require an Engine-created member")
                volume = name(mount["source"])
                expected = mount["externalDirectory"]
                local = external_volume_directory(pin_base.parent.parent, volume, expected)
                item = {"source": str(local), "kind": "directory", "volumeName": volume, "externalDirectory": expected}
            elif mount["type"] == "bind":
                local = Path(mount["source"])
                require(local.is_absolute() and local.is_dir() and not mount.get("noCopy"), "Expected an existing directory bind")
                local = local.resolve(strict=True)
                bindings.append((str(local), identify(local)))
                item = {"source": str(local), "kind": "directory"}
            else:
                require(mount["type"] == "volume", "Unknown pod mount type")
                volume = name(mount["source"])
                require(volume not in volumes, "An ext4 volume may be attached only once in a pod")
                volumes.add(volume)
                item = {"source": volume, "kind": "ext4", "noCopy": mount.get("noCopy", False)}
            member["mounts"].append(dict(item, destination=dest, readOnly=ro))
        member["mounts"].sort(key=lambda mount: mount_order_key(mount["destination"]))
        members.append(member)
    config = {"id": project, "cpus": cpus, "memoryMiB": mem, "kernel": str(kernel), "members": members}
    if networks is not None:
        from project_network import validate
        validate(members, networks, mem, available, allow_unused="engineContainerIDs" in spec)
        config["projectNetworks"] = networks
        keys = spec["projectNetworkKeys"]
        require(isinstance(keys, dict) and set(keys) == set(networks) and all(isinstance(k, str) and k for k in keys.values()),
                "Invalid Compose network names")
        config["projectNetworkKeys"] = keys
    if "engineContainerIDs" in spec or "engineNetworkIDs" in spec:
        ids, network_ids = spec["engineContainerIDs"], spec["engineNetworkIDs"]
        require(networks and isinstance(ids, dict) and set(ids) == set(roots)
                and isinstance(network_ids, dict) and set(network_ids) == set(networks), "Invalid Engine resources")
        container_ids = {key: item["id"] for key, item in ids.items()}
        values = list(container_ids.values()) + list(network_ids.values())
        require(all(isinstance(v, str) and re.fullmatch(r"[a-f0-9]{64}", v) for v in values)
                and len(set(values)) == len(values), "Invalid or duplicate Engine identities")
        config.update(engineContainerIDs=container_ids, engineNetworkIDs=network_ids, deferMemberStart=True)
    fingerprint = hashlib.sha256(json.dumps([config, pins, bindings, identify(kernel)], sort_keys=True).encode()).hexdigest()
    if "engineContainerIDs" in config:
        from engine_follower import topology
        config["engineTopology"] = topology(config, pins, bindings, identify(kernel))
    if networks is None:
        provider, peer = members
        layout = [project, cpus, mem, str(kernel), identify(kernel), init_digest, bindings,
                  provider["name"], provider["mounts"], peer, pins["service:" + peer["name"]]]
        config["replacementTopology"] = hashlib.sha256(json.dumps(layout, sort_keys=True).encode()).hexdigest()
    # Derived Docker inspect metadata must not change the identity of a pre-existing live pod.
    for member in members:
        member["docker"] = image_metadata[member["name"]]
    return config, init, roots, pins, fingerprint


def volume_paths(state, volume, record):
    base = private_dir(state / "volumes")
    final = base / (name(volume) + ".ext4")
    stage = base / record["stage"]
    require(re.fullmatch(r"\.new-[0-9a-f]{24}", stage.name) and stage.parent == base, "Invalid volume staging path")
    return final, stage


def recover_volume(state, volume, record):
    final, stage = volume_paths(state, volume, record)
    if "inode" not in record:
        require(not os.path.lexists(final), "Unexpected existing unowned volume")
        if os.path.lexists(stage):
            private_file(stage)
            stage.unlink()
        return None
    if not os.path.lexists(final):
        if record.get("deleting") and not os.path.lexists(stage):
            return None
        private_file(stage)
        require(identify(stage) == record["inode"], "Staged volume identity changed")
        os.rename(stage, final)
    private_file(final)
    require(identify(final) == record["inode"] and not os.path.lexists(stage), "Pod volume identity changed")
    return final


def managed_volume(state, mount, rootfs, supervisor, cli):
    volume = mount["source"]
    ledger_path = state / "volumes.json"
    ledger = load(ledger_path)
    if volume in ledger:
        require(not ledger[volume].get("deleting"), "Finish interrupted volume removal with pod down --volumes")
        existing = recover_volume(state, volume, ledger[volume])
        if existing:
            return existing
    record = {"stage": ".new-" + secrets.token_hex(12)}
    final, stage = volume_paths(state, volume, record)
    require(not os.path.lexists(final) and not os.path.lexists(stage), "Unowned volume occupies the requested name")
    ledger[volume] = record
    save(ledger_path, ledger)
    if mount["noCopy"]:
        cmd = [supervisor, "--create-volume", stage, "1024"]
    else:
        cmd = [cli, "pod-seed-volume", "--rootfs", rootfs, "--destination", mount["destination"],
               "--output", stage, "--size-mib", "1024"]
    subprocess.run(cmd, check=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)
    private_file(stage)
    record["inode"] = identify(stage)
    save(ledger_path, ledger)
    return recover_volume(state, volume, record)


def drop_volumes(state, only=None):
    ledger = load(state / "volumes.json")
    # Check all identities before removing the first disk. Only recorded disk paths are ever removed.
    files = {k: recover_volume(state, k, v) for k, v in ledger.items() if only is None or k == only}
    for key in files:
        ledger[key]["deleting"] = True
    save(state / "volumes.json", ledger)
    for key, path in files.items():
        if path:
            path.unlink()
        del ledger[key]
        save(state / "volumes.json", ledger)


class VolumeAttached(ValueError):
    """The volume is healthy and its owning VM still has it attached."""


def require_detached_volume(state, record, volume):
    path = generation(state, record)
    disk = str(state / "volumes" / (volume + ".ext4"))
    def attached(member):
        return (disk in member.get("followerVolumeBackings", {})
                or any(m["kind"] == "ext4" and m["source"] == disk for m in member["mounts"]))
    boot = load(path / "config.json")
    def original_vm_attached(member):
        owner = member.get("namespaceOwner")
        return ("engineContainerIDs" not in boot or
                record["engineContainerIDs"].get(owner) == boot["engineContainerIDs"][owner] or
                record["engineContainerIDs"].get(member["name"]) == boot["engineContainerIDs"][member["name"]])
    members = [member for member in boot["members"] if original_vm_attached(member)]
    # A live owner can appear in supervisor status before an interrupted add is
    # committed to host state. Keep its backing until removal has detached the VM.
    from replace_provider import staged_member
    incarnations = set(record.get("incarnations", {}).values())
    pending = record.get("pendingFollower", {})
    if pending.get("kind") == "owner":
        incarnations.add(pending["incarnation"])
    members.extend(staged_member(path, record, nonce) for nonce in incarnations)
    if any(attached(member) for member in members):
        receipt = load(state / "volumes.json")[volume]
        final, stage = volume_paths(state, volume, receipt)
        private_file(final)
        require(not receipt.get("deleting") and identify(final) == receipt.get("inode") and not os.path.lexists(stage),
                "Attached volume backing identity changed")
        raise VolumeAttached("Volume is attached to a live or pending member of this project")


def supervisor_path(selected):
    if selected:
        path = Path(selected).expanduser().resolve(strict=True)
        require(path.is_file() and os.access(path, os.X_OK), "Expected an executable PodSupervisor")
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", path], check=True)
        return path
    return runtime_binary("PodSupervisor")


def dockair_binary():
    return os.environ.get("DOCKAIR_POD_DOCKAIR") or str(
        PACKAGE.parent / "dockair" if packaged() else PACKAGE.parents[1] / "bin/dockair")


def check_member_security(view, members):
    if any(m.get("sysPtrace") or m.get("seccompUnconfined") for m in members):
        require(view.get("supportsMemberSecurityOptions") is True,
                "The running supervisor cannot apply the requested debugger process options")


def initialize(state, project):
    owner = state / "owner.json"
    if os.path.lexists(owner):
        require(load(owner) == {"schema": 1, "id": project}, "Pod project identity does not match")
    else:
        require(set(os.listdir(state)) <= {"project.lock", "action.lock"}, "Refusing to adopt a populated state directory")
        save(owner, {"schema": 1, "id": project})
    volumes = state / "volumes"
    volumes.mkdir(mode=0o700, exist_ok=True)
    private_dir(volumes)
    if not os.path.lexists(state / "volumes.json"):
        require(not os.listdir(volumes), "Volume ledger is missing for a populated directory")
        save(state / "volumes.json", {})


def status(state, record, view=None):
    if view is None:
        view = contact(generation(state, record), {"op": "status"})
    engine = {}
    if "engineContainerIDs" in record:
        require(view.get("deferMemberStart") is True, "Engine lifecycle requires a deferred-start supervisor")
        require(set(view["members"]) == set(record["engineContainerIDs"]), "Engine membership changed during observation")
        for service in record["engineContainerIDs"]:
            expected = record.get("incarnations", {}).get(service, record["generation"])
            require(view["members"][service].get("incarnation", record["generation"]) == expected,
                    "Engine member identity changed during observation")
        stale = record.get("staleFollowerOwners", {})
        require(set(stale) == set(view.get("staleFollowers", [])), "Engine follower namespace binding changed")
        engine = {"engineContainerIDs": record["engineContainerIDs"],
                  "supportsHealthChecks": view.get("supportsHealthChecks") is True,
                  "supportsMemberSecurityOptions": view.get("supportsMemberSecurityOptions", False),
                  "replaceableFollowers": view.get("replaceableFollowers", []),
                  "replaceableOwners": view.get("replaceableOwners", []),
                  "replaceableOwnerGroups": view.get("replaceableOwnerGroups", {}),
                  "staleFollowers": view.get("staleFollowers", []),
                  "staleFollowerOwners": stale,
                  "enrollableOwners": view.get("enrollableOwners", []),
                  "liveBindOwners": view.get("liveBindOwners", []),
                  "addedFollowers": view.get("addedFollowers", []),
                  "addedOwners": view.get("addedOwners", [])}
        if view.get("supportsOwnerEnrollment") is True and "engineTopology" in record:
            boot = load(generation(state, record) / "config.json")
            engine.update(supportsOwnerEnrollment=True, engineNetworkIDs=boot["engineNetworkIDs"],
                          projectNetworkKeys=boot["projectNetworkKeys"])
    if record.get("projectNetworking"):
        require(isinstance(view.get("endpoints"), dict) and set(view["endpoints"]) == set(view["members"])
                and isinstance(view.get("publishedPorts"), dict),
                "Supervisor did not report the project networks; rebuild or select a project-networking supervisor")
    return {"id": load(state / "owner.json")["id"], "state": "running", "members": view["members"],
            "generation": record["generation"], **engine, **{k: view[k] for k in ("endpoints", "publishedPorts") if k in view}}


def lease_after_stop(state):
    deadline = time.monotonic() + 30
    while True:
        fd = take_lease(state)
        if fd is not None:
            return fd
        require(time.monotonic() < deadline, "Pod still owns its VM disks after stop; try down again")
        time.sleep(0.1)


def up(args, spec):
    require(isinstance(spec, dict), "Invalid pod configuration")
    identities = spec.get("engineContainerIDs", {})
    require(isinstance(identities, dict) and all(isinstance(item, dict) for item in identities.values()),
            "Invalid Engine container identities")
    if any(item.get("pinned") is True for item in identities.values()):
        from engine_images import cache_lock
        # Protect source clones against concurrent release until the generation owns its own roots.
        with cache_lock(args.state_dir, shared=True) as base:
            require(base is not None, "Missing Docker container image pin cache")
            return _up(args, spec, base)
    return _up(args, spec)


def _up(args, spec, pin_base=None):
    state = args.state_dir
    spec = running_engine_resources(spec, state)
    store = args.store.resolve(strict=True)
    cfg, init, roots, pins, fingerprint = resolve(spec, store, pin_base) if pin_base is not None else resolve(spec, store)
    networked = "projectNetworks" in cfg
    require(not networked or not getattr(args, "live_replacement", False),
            "Live provider replacement is supported only in a two-member loopback pod")
    with project_lock(state, create=True) as lock, ExitStack() as startup:
        initialize(state, cfg["id"])
        record_path = state / "state.json"
        coordinated = state.parent.name == "pods" and (networked or
                      (os.path.lexists(record_path) and load(record_path).get("projectNetworking")))
        if coordinated:
            from project_network import startup_lock
            startup.enter_context(startup_lock(state.parent))
        lease = take_lease(state)
        if lease is None:
            startup.close()
            record = load(record_path)
            path = generation(state, record)
            if "pendingFollower" in record:
                from engine_follower import reconcile
                reconcile(state, path, record)
            if (record["fingerprint"] is None and record.get("engineTopology") and
                    record["engineTopology"] == cfg.get("engineTopology") and
                    record["engineContainerIDs"] == cfg.get("engineContainerIDs") and record["images"] == pins):
                # Removal can run after other mounts or image tags become unavailable. Once the
                # full remaining plan resolves, restore its exact fingerprint from the verified topology.
                record["fingerprint"] = fingerprint
                save(record_path, record)
            if "pending" in record or record["fingerprint"] != fingerprint:
                from replace_provider import reconcile, replace
                require(record.get("replacementTopology"), "Pod configuration or images changed; run pod down before up")
                fcntl.flock(lock, fcntl.LOCK_SH)
                reconcile(state, path, record)
                if record["fingerprint"] != fingerprint or "pending" in record:
                    replace(state, path, record, cfg, roots, pins, fingerprint)
            if len(record.get("staged", {})) > len(record.get("incarnations", {})):
                from replace_provider import collect_retired
                collect_retired(state, path, record, contact(path, {"op": "status"}))
            if getattr(args, "live_replacement", False):
                require(record.get("replacementTopology"), "Run pod down and up --live-replacement once to enable replacement")
            require(record["fingerprint"] == fingerprint, "Pod configuration or images changed; run pod down before up")
            # A supervisor from an earlier release already owns these disks and processes.
            # Refresh only the inspect metadata when its original Compose file is supplied.
            config_path = path / "config.json"
            current = load(config_path)
            metadata = {m["name"]: m["docker"] for m in cfg["members"] if "docker" in m}
            changed = False
            for member in current["members"]:
                fresh = metadata.get(member["name"])
                if (fresh is not None and member.get("docker") != fresh
                        and member["name"] not in record.get("incarnations", {})):
                    member["docker"] = fresh
                    changed = True
            if changed:
                save(config_path, current)
            return status(state, record)
        process = None
        record = None
        try:
            stock = state.parent.parent / "state.json"
            if state.parent.name == "pods" and stock.exists():
                private_file(stock)
                with stock.open("rb") as gateway_state:
                    snapshot = json.load(gateway_state)
                require(snapshot.get("Schema") == 1, "Unknown gateway state schema")
                if networked:
                    names = {n.lower() for n in cfg["projectNetworks"]}
                    for stored in snapshot.get("Networks", {}).values():
                        stored_name = stored["Name"]
                        require(stored_name.lower() not in names,
                                "DockAir network record already uses " + stored_name)
                    for claimed in snapshot.get("EnginePodNetworks", {}).values():
                        net = claimed["Name"]
                        if net.lower() in names:
                            require(cfg.get("engineNetworkIDs", {}).get(net) == claimed["Id"] and
                                    claimed["Labels"]["com.docker.compose.project"] == cfg["id"],
                                    "Engine project already owns network " + net)
                occupied = {row["Name"] for row in snapshot["Containers"].values()}
                for member in cfg["members"]:
                    container_name = cfg["id"] + "-" + member["name"] + "-1"
                    require(container_name not in occupied, "A stock container already uses " + container_name)
                    for cid, claimed in snapshot.get("EnginePodContainers", {}).items():
                        if claimed["name"] == container_name and not claimed.get("removed"):
                            require(cfg.get("engineContainerIDs", {}).get(member["name"]) == cid,
                                    "Engine project already owns container " + container_name)
            if coordinated and networked:
                from project_network import check_network_names
                check_network_names(state, cfg["projectNetworks"])
            if os.path.lexists(record_path):
                remove_generation(state, load(record_path))
            nonce = secrets.token_hex(12)
            path = (NETWORK_RUN_ROOT if networked else RUN_ROOT) / ("da-pod-" + nonce)
            path.mkdir(mode=0o700)
            save(path / "owner.json", {"state": str(state), "generation": nonce})
            record = {"directory": str(path), "directoryID": identify(path), "generation": nonce,
                      "fingerprint": fingerprint, "images": pins}
            if networked:
                record["projectNetworking"] = True
                if "engineContainerIDs" in cfg:
                    record["engineContainerIDs"] = cfg["engineContainerIDs"]
                if "engineTopology" in cfg:
                    record["engineTopology"] = cfg["engineTopology"]
                record["projectNetworks"] = cfg["projectNetworks"]
            save(record_path, record)
            # A concurrent startup can now see the names protected by our worker lease.
            startup.close()
            supervisor = supervisor_path(args.supervisor)
            cli = dockair_binary()
            cfg["initfs"] = str(path / "init.ext4")
            clone(init, Path(cfg["initfs"]))
            if networked:
                from project_network import prepare
                supervisor = prepare(cfg, path, init, supervisor)
            if "engineTopology" in cfg:
                from engine_follower import eligible_owners
                from replace_provider import prepare_manager
                prepare_manager(path, cfg, init, owners=sorted(eligible_owners(cfg["members"])))
            if getattr(args, "live_replacement", False):
                from replace_provider import prepare_manager
                prepare_manager(path, cfg, init)
                record["replacementTopology"] = cfg["replacementTopology"]
                save(record_path, record)
            for i, member in enumerate(cfg["members"]):
                target = path / ("root-" + str(i) + ".ext4")
                clone(roots[member["name"]], target)
                member["rootfs"] = str(target)
                for mount in member["mounts"]:
                    if mount["kind"] == "ext4":
                        mount["source"] = str(managed_volume(state, mount, target, supervisor, cli))
                        del mount["noCopy"]
            # Initial image unpacking and supervisor preparation can take time. Check each external
            # directory again before handing its path to Virtualization.framework.
            for member in cfg["members"]:
                for mount in member["mounts"]:
                    if "externalDirectory" in mount:
                        external_volume_directory(state.parent.parent, mount["volumeName"], mount["externalDirectory"])
            save(path / "config.json", cfg)
            with (path / "supervisor.log").open("xb") as log:
                process = subprocess.Popen([supervisor, path], cwd=path, start_new_session=True,
                                           env={"PATH": os.defpath, "DOCKAIR_POD_LEASE_FD": str(lease)},
                                           stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT, pass_fds=(lease,))
            # Child now keeps its open-file-description lock throughout the VM's life.
            os.close(lease)
            lease = None
            deadline = time.monotonic() + 120
            while True:
                require(process.poll() is None, f"Pod supervisor exited during startup (exit {process.returncode}); "
                        f"see {state / 'last-start.log'}")
                if (path / "control.sock").is_socket():
                    try:
                        result = status(state, record)
                    except (ConnectionRefusedError, FileNotFoundError):
                        pass
                    else:
                        check_member_security(result, cfg["members"])
                        # CLI processes normally exit here. A long-lived caller also
                        # needs to reap the independently running supervisor on exit.
                        threading.Thread(target=process.wait, daemon=True).start()
                        return result
                require(time.monotonic() < deadline, "Timed out starting pod")
                time.sleep(0.15)
        except BaseException:
            if process and process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=10)
            if lease is None:
                lease = lease_after_stop(state)
            if record is not None and os.path.lexists(record_path):
                # Keep the last supervisor diagnostics only in private project state.
                log = generation(state, record) / "supervisor.log"
                if log.exists():
                    os.replace(log, state / "last-start.log")
                remove_generation(state, record)
            raise
        finally:
            if lease is not None:
                os.close(lease)


def control(args):
    state, action = args.state_dir, args.action
    if action in ("down", "status", "remove-volume") and not os.path.lexists(state):
        return {"state": "stopped", "members": {}}
    exclusive = action in ("down", "remove-volume", "status", "start-member", "stop-member")
    with project_lock(state, shared=not exclusive) as lock:
        owner = load(state / "owner.json")
        require(owner["schema"] == 1, "Unknown pod state schema")
        record_path = state / "state.json"
        record = load(record_path) if os.path.lexists(record_path) else None
        lease = take_lease(state, shared=action not in ("down", "remove-volume"))
        try:
            engine_id = getattr(args, "engine_id", None)
            view = None
            if (lease is None and record and "pendingFollower" in record and
                    (action in ("start-member", "stop-member", "status") or (action == "down" and engine_id))):
                from engine_follower import reconcile
                from replace_provider import collect_retired
                path = generation(state, record)
                if action != "down":
                    fcntl.flock(lock, fcntl.LOCK_SH)
                view = reconcile(state, path, record)
                fcntl.flock(lock, fcntl.LOCK_EX)
                collect_retired(state, path, record, view)
            if engine_id and record:
                require(record.get("engineContainerIDs", {}).get(name(args.service)) == engine_id,
                        "Engine container identity changed")
            if action == "start-member" and record:
                require(args.service not in record.get("staleFollowerOwners", {}),
                        "Recreate the follower against the current owner container ID")
            if action == "remove-volume":
                volume = name(args.volume)
                if lease is None:
                    require_detached_volume(state, record, volume)
                drop_volumes(state, only=volume)
                return {"removed": volume}
            if action == "down":
                if lease is None:
                    path = generation(state, record)
                    try:
                        contact(path, {"op": "stop"}, timeout=60)
                    except (FileNotFoundError, ConnectionError):
                        pass  # An already exiting supervisor still owns its lease until it is safe to remove disks.
                    lease = lease_after_stop(state)
                if record:
                    remove_generation(state, record)
                if args.volumes:
                    drop_volumes(state)
                return {"id": owner["id"], "state": "stopped", "members": {}}
            if lease is not None:
                require(action == "status", "Pod is stopped")
                return {"id": owner["id"], "state": "stopped", "members": {}}
            require(record, "Live pod has no recorded generation")
            if action in ("stream-exec", "resize-exec") or (action == "logs" and getattr(args, "generation", None)):
                pending = record.get("pending", {})
                allowed = {record.get("incarnations", {}).get(args.service, record["generation"])}
                if pending.get("provider") == args.service:
                    allowed.add(pending["incarnation"])
                follower = record.get("pendingFollower", {})
                if follower.get("service") == args.service:
                    allowed.add(follower["incarnation"])
                require(args.generation in allowed, "Pod generation changed")
            if action == "status":
                return status(state, record, view)
            if action == "port":
                from project_network import port
                view = contact(generation(state, record), {"op": "status"})
                print(port(view, name(args.service), args.target))
                return 0
            path = generation(state, record)
        finally:
            if lease is not None:
                os.close(lease)
    # A long-running exec must not prevent a second client from stopping the pod.
    message = {"op": action, "member": name(args.service)}
    if engine_id and action in ("start-member", "stop-member"):
        message["expectedIncarnation"] = record.get("incarnations", {}).get(args.service, record["generation"])
    if action == "stop-member":
        message["timeoutSeconds"] = args.timeout
        if args.signal:
            message["signal"] = args.signal
    if getattr(args, "generation", None):
        message["expectedIncarnation"] = args.generation
    if action == "logs" and args.docker_stream:
        require(args.generation, "Docker logs require a generation")
        result = contact(path, dict(message, dockerLogs=True))
        if "logJournalBase64" not in result:
            return 3  # The running supervisor predates ordered Docker logs.
        return {"journal": result["logJournalBase64"], "dropped": result["logDroppedBytes"]}
    if action == "stream-exec":
        from stream_exec import execute
        return execute(control_socket(path), args, load)
    if action == "resize-exec":
        message.update(execID=args.exec_id, rows=args.rows, cols=args.cols)
    if action == "exec":
        command = args.command[1:] if args.command[:1] == ["--"] else args.command
        require(command, "Specify the exec command after '--'")
        require(1 <= args.timeout <= 3600, "Invalid exec timeout")
        message.update(command=command, timeoutSeconds=args.timeout)
    elif action == "signal":
        message["signal"] = args.signal
    result = contact(path, message, timeout=getattr(args, "timeout", 30) + 5)
    if action in ("logs", "exec"):
        sys.stdout.buffer.write(base64.b64decode(result["stdoutBase64"], validate=True))
        sys.stderr.buffer.write(base64.b64decode(result["stderrBase64"], validate=True))
        sys.stdout.buffer.flush()
        sys.stderr.buffer.flush()
        dropped = (result["stdoutDroppedBytes"], result["stderrDroppedBytes"])
        if any(dropped):
            print(f"dockair pod: output truncated ({dropped[0]} stdout bytes, {dropped[1]} stderr bytes dropped)",
                  file=sys.stderr)
        if not result.get("ok"):
            raise ValueError(result.get("error", "Pod exec failed"))
        return result.get("exitCode", 0)
    return result


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(required=True, dest="action")
    inventory_parser = commands.add_parser("inventory")
    inventory_parser.add_argument("--state-dir", type=Path, required=True)
    inventory_parser.add_argument("--details", action="store_true")
    for action in ("prepare-engine-image", "release-engine-image"):
        cmd = commands.add_parser(action)
        cmd.add_argument("--state-dir", type=Path, required=True)
        cmd.add_argument("--service", required=True)
        cmd.add_argument("--engine-id", required=True)
        cmd.add_argument("--image", required=True)
        cmd.add_argument("--image-id", required=True)
        if action == "prepare-engine-image":
            cmd.add_argument("--store", type=Path, default=os.environ.get("DOCKAIR_POD_STORE") or STOCK_STORE)
    for action in ("up", "replace-follower", "replace-owner", "add-follower", "remove-follower", "add-owner", "remove-owner",
                   "status", "port", "exec", "stream-exec", "resize-exec", "logs", "signal",
                   "start-member", "stop-member", "remove-volume", "down"):
        cmd = commands.add_parser(action)
        cmd.add_argument("--state-dir", type=Path, required=True)
        if action == "up":
            cmd.add_argument("--live-replacement", action="store_true")
            cmd.add_argument("--supervisor", default=os.environ.get("DOCKAIR_POD_SUPERVISOR"))
        if action in ("up", "replace-follower", "replace-owner", "add-follower", "add-owner"):
            cmd.add_argument("--config", type=Path)
            cmd.add_argument("--store", type=Path, default=os.environ.get("DOCKAIR_POD_STORE") or STOCK_STORE)
        if action in ("replace-owner", "add-follower", "remove-follower", "add-owner", "remove-owner"):
            cmd.add_argument("--generation", required=True)
        if action in ("add-follower", "remove-follower"):
            cmd.add_argument("--owner-engine-id", required=True)
        if action in ("replace-follower", "replace-owner"):
            cmd.add_argument("--previous-engine-id", required=True)
        if action in ("replace-follower", "replace-owner", "add-follower", "remove-follower", "add-owner", "remove-owner"):
            cmd.add_argument("--service", required=True)
            cmd.add_argument("--engine-id", required=True)
        if action in ("down", "status"):
            cmd.add_argument("--service")
        if action == "down":
            cmd.add_argument("--volumes", action="store_true")
        if action in ("start-member", "stop-member", "down", "status"):
            cmd.add_argument("--engine-id")
        if action == "remove-volume":
            cmd.add_argument("--volume", required=True)
        if action == "stop-member":
            cmd.add_argument("--timeout", type=int, default=10)
            cmd.add_argument("--signal")
        if action in ("exec", "stream-exec", "resize-exec", "logs", "signal", "port", "start-member", "stop-member"):
            cmd.add_argument("--service", required=True)
        if action == "port":
            cmd.add_argument("--target", type=int, required=True)
        if action in ("stream-exec", "resize-exec"):
            cmd.add_argument("--generation", required=True)
        if action == "logs":
            cmd.add_argument("--generation")
            cmd.add_argument("--docker-stream", action="store_true")
        if action == "stream-exec":
            cmd.add_argument("--request-file", type=Path)
            cmd.add_argument("--ready-file", type=Path)
        if action == "resize-exec":
            cmd.add_argument("--exec-id", required=True)
            cmd.add_argument("--rows", type=int, required=True)
            cmd.add_argument("--cols", type=int, required=True)
        if action == "exec":
            cmd.add_argument("--timeout", type=int, default=60)
            cmd.add_argument("command", nargs=argparse.REMAINDER)
        if action == "signal":
            cmd.add_argument("signal", choices=["TERM", "KILL"])
    args = parser.parse_args()
    require(args.state_dir.is_absolute() and not args.state_dir.is_symlink(), "--state-dir must be an absolute directory")
    args.state_dir = args.state_dir.resolve()
    if args.action in ("prepare-engine-image", "release-engine-image"):
        from engine_images import command
        result = command(args)
    elif args.action == "inventory":
        from pod_inventory import inventory
        result = inventory(args.state_dir, args.details)
    elif args.action in ("remove-follower", "remove-owner"):
        from engine_follower import remove
        result = remove(args, new_owner=args.action == "remove-owner")
    elif args.action in ("up", "replace-follower", "replace-owner", "add-follower", "add-owner"):
        if args.config:
            spec = load(args.config)
        else:
            data = sys.stdin.buffer.read(MAX_MESSAGE + 1)
            require(len(data) <= MAX_MESSAGE, "Project configuration exceeds size limit")
            spec = json.loads(data)
        if args.action in ("replace-follower", "replace-owner"):
            from engine_follower import replace
            result = replace(args, spec, new_owner=args.action == "replace-owner")
        elif args.action in ("add-follower", "add-owner"):
            from engine_follower import add
            result = add(args, spec, new_owner=args.action == "add-owner")
        else:
            result = up(args, spec)
    else:
        result = control(args)
    if isinstance(result, int):
        return result
    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except VolumeAttached as error:
        print("dockair pod:", str(error), file=sys.stderr)
        sys.exit(75)
    except (ValueError, KeyError, OSError, RuntimeError, subprocess.SubprocessError) as error:
        print("dockair pod:", str(error), file=sys.stderr)
        sys.exit(125 if sys.argv[1:2] == ["stream-exec"] else 1)

"""Runtime assets shipped with the optional prebuilt pod host."""
import hashlib
import os
from pathlib import Path
import re
import stat


PACKAGE = Path(__file__).resolve().parent
EXECUTABLES = ("PodSupervisor", "loop-manager", "project-dns")
FILES = tuple(sorted((*EXECUTABLES, "Package.resolved", "engine_follower.py", "engine_images.py",
                      "host.py", "packaged_assets.py", "pod_inventory.py", "project_network.py",
                      "replace_provider.py", "stream_exec.py", "verify.py")))
MANIFEST = "SHA256SUMS"


def packaged(directory=PACKAGE):
    # The installed and source-built bundles both use dockair-pod. A bundle
    # relocated under another name must never fall back to the source builders.
    return directory.name == "dockair-pod" or not (directory / "Package.swift").is_file()


def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            checksum.update(chunk)
    return checksum.hexdigest()


def check_file(path, executable=False):
    info = path.lstat()
    if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_mode & 0o022
            or (executable and not os.access(path, os.X_OK))):
        raise ValueError("Invalid pod bundle file: " + str(path))


def read_manifest(directory):
    if directory.is_symlink() or {p.name for p in directory.iterdir()} != {*FILES, MANIFEST}:
        raise ValueError("Unexpected or missing files in pod bundle: " + str(directory))
    manifest = directory / MANIFEST
    check_file(manifest)
    with manifest.open("rb") as stream:
        contents = stream.read(8193)
    lines = contents.splitlines(keepends=True)
    if len(contents) > 8192 or len(lines) != len(FILES):
        raise ValueError("Invalid pod bundle manifest")
    checksums = {}
    for name, line in zip(FILES, lines):
        if not re.fullmatch(rb"[0-9a-f]{64}  " + re.escape(name.encode()) + b"\n", line):
            raise ValueError("Invalid pod bundle manifest entry for " + name)
        check_file(directory / name, name in EXECUTABLES)
        checksums[name] = line[:64].decode("ascii")
    return checksums


def verified_file(directory, name, checksums):
    path = directory / name
    if digest(path) != checksums[name]:
        raise ValueError("Pod bundle checksum mismatch: " + name)
    return path


def verify_bundle(directory, include_binaries=True):
    checksums = read_manifest(directory)
    for name in FILES:
        if include_binaries or name not in EXECUTABLES:
            verified_file(directory, name, checksums)


def runtime_binary(name):
    if name not in EXECUTABLES:
        raise ValueError("Unknown pod binary: " + name)
    if packaged():
        return verified_file(PACKAGE, name, read_manifest(PACKAGE))
    if name == "PodSupervisor":
        from build_supervisor import build_supervisor
        return build_supervisor()
    if name == "loop-manager":
        from build_manager import build_manager
        return build_manager()
    from build_project_dns import build_project_dns
    return build_project_dns()

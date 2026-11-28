#!/usr/bin/env python3
"""Build and check the development probe. Only 'run' boots a guest."""
import argparse
import ctypes
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import signal
import stat
import subprocess
import tempfile
import time
import uuid


PACKAGE = Path(__file__).resolve().parent
WORK = PACKAGE.parents[1] / ".build/dockair-pod"
PYTHON_IMAGE = "docker.io/library/python:3.12-alpine"
ENTITLEMENTS = {"com.apple.security.virtualization": True}


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def build(work):
    options = ["swift", "build", "--package-path", PACKAGE, "--scratch-path", WORK / "scratch",
               "--cache-path", WORK / "cache", "--force-resolved-versions", "--jobs", "4"]
    subprocess.run([*options, "--product", "PodProbe"], check=True)
    products = Path(subprocess.check_output([*options, "--show-bin-path"], text=True).strip())
    binary = work / "PodProbe"
    shutil.copy2(products / "PodProbe", binary)
    entitlements = work / "vz.entitlements"
    entitlements.write_bytes(plistlib.dumps(ENTITLEMENTS))
    subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none",
                    "--entitlements", entitlements, binary], check=True)
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", binary], check=True)
    actual = subprocess.check_output(["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", binary],
                                     stderr=subprocess.DEVNULL)
    require(plistlib.loads(actual) == ENTITLEMENTS, "unexpected verifier entitlements")
    return binary


def blob_path(store, descriptor):
    algorithm, separator, digest = descriptor["digest"].partition(":")
    require(algorithm == "sha256" and separator and re.fullmatch("[0-9a-f]{64}", digest),
            "invalid cached OCI digest")
    path = store / "content/blobs/sha256" / digest
    require(path.is_file() and path.resolve() == path, f"missing regular cached OCI blob {digest}")
    return path


def read_blob(store, descriptor):
    path = blob_path(store, descriptor)
    data = path.read_bytes()
    require(len(data) == descriptor["size"] and sha(data) == path.name, f"corrupt cached OCI metadata {path.name}")
    return json.loads(data)


def cached_manifest(store, state, reference):
    require(reference in state, f"missing cached image {reference}")
    descriptor = state[reference]
    manifest = read_blob(store, descriptor)
    if "manifests" in manifest:
        matches = [item for item in manifest["manifests"] if item.get("platform", {}).get("os") == "linux"
                   and item["platform"].get("architecture") == "arm64"]
        require(len(matches) == 1, f"{reference} needs exactly one Linux ARM64 manifest")
        descriptor = matches[0]
        manifest = read_blob(store, descriptor)
    return descriptor["digest"], manifest


def image_defaults(store, manifest, reference):
    config = read_blob(store, manifest["config"])
    require((config["os"], config["architecture"]) == ("linux", "arm64"), f"unexpected platform for {reference}")
    return config.get("config", {})


class MissingSnapshot(ValueError):
    """The image service has not published a snapshot directory for this manifest."""


def cached_snapshot(store, digest, reference):
    folder = store / "snapshots" / digest.split(":")[1]
    disk = folder / "snapshot"
    require(folder.parent.resolve() == folder.parent, "unexpected symlink in snapshot store")
    try:
        mode = folder.lstat().st_mode
    except FileNotFoundError as error:
        raise MissingSnapshot(f"missing regular ext4 snapshot for {reference}: {disk}") from error
    require(stat.S_ISDIR(mode), f"invalid snapshot directory for {reference}: {folder}")
    info_path = folder / "snapshot-info"
    for path in (disk, info_path):
        require(path.is_file() and not path.is_symlink(), f"missing or invalid snapshot file for {reference}: {path}")
    info = json.loads(info_path.read_bytes())
    require(isinstance(info, dict) and isinstance(info.get("source"), str) and Path(info["source"]).resolve() == disk
            and info.get("destination") == "/" and isinstance(info.get("type"), dict)
            and isinstance(info["type"].get("block"), dict) and info["type"]["block"].get("format") == "ext4",
            f"snapshot mount mismatch for {reference}")
    return disk


def cached_image(store, state, reference):
    digest, manifest = cached_manifest(store, state, reference)
    defaults = image_defaults(store, manifest, reference)
    return cached_snapshot(store, digest, reference), digest, defaults


def snapshot(store, state, reference):
    disk, digest, _ = cached_image(store, state, reference)
    return disk, digest


def inputs(store):
    pins = json.loads((PACKAGE / "Package.resolved").read_bytes())["pins"]
    sdk = next(pin["state"] for pin in pins if pin["identity"] == "containerization")
    state = json.loads((store / "state.json").read_bytes())
    images = {"init": f'ghcr.io/apple/containerization/vminit:{sdk["version"]}', "app": PYTHON_IMAGE}
    disks, manifests = {}, {}
    for role, reference in images.items():
        disks[role], manifests[reference] = snapshot(store, state, reference)
    kernel = (store / "kernels/default.kernel-arm64").resolve(strict=True)
    require(kernel.parent == store / "kernels" and kernel.is_file(), "default kernel resolves outside the stock store")
    return disks, kernel, {"sdk": sdk, "images": manifests, "kernel": kernel.name,
                           "kernel_sha256": sha(kernel.read_bytes())}


def clone(source, destination):
    library = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    if library.clonefile(os.fsencode(source), os.fsencode(destination), 0):
        raise OSError(ctypes.get_errno(), f"APFS clonefile failed for {source}")
    before, after = source.stat(), destination.stat()
    require(before.st_dev == after.st_dev and before.st_ino != after.st_ino and before.st_size == after.st_size,
            "ext4 clone needs its own inode on the source volume")
    destination.chmod(0o600)


def run(binary, disks, kernel, evidence):
    nonce = str(uuid.uuid4()).upper()
    with tempfile.TemporaryDirectory(dir=evidence, prefix="disks-") as scratch:
        path = Path(scratch)
        for source, name in (("init", "init"), ("app", "server"), ("app", "client")):
            clone(disks[source], path / (name + ".ext4"))
        bootlog = evidence / "kernel.log"
        bootlog.touch(mode=0o600)
        before = time.monotonic()
        with (evidence / "stdout").open("wb") as out, (evidence / "stderr").open("wb") as err:
            process = subprocess.Popen([binary, path, kernel, bootlog, nonce], stdout=out, stderr=err)
            try:
                status = process.wait(timeout=75)
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait()
        require(status == 0, f"probe exited {status}, see {evidence / 'stderr'} and kernel.log")
        result = json.loads((evidence / "stdout").read_bytes())
        require(result["nonce"] == nonce and result["pod_stopped"], "missing nonce or successful pod stop")
    require(not path.exists(), "private ext4 clones still exist")
    result.update(private_disks_removed=True, wall_seconds_including_teardown=time.monotonic() - before)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["check", "run"])
    parser.add_argument("--store", type=Path, default=Path.home() / "Library/Application Support/com.apple.container")
    parser.add_argument("--evidence-dir", type=Path, default=WORK,
                        help="parent directory for receipts and private disks on the stock store's APFS volume")
    parser.add_argument("--expect-inputs", type=Path, help="require the same VM inputs as an earlier inputs.json")
    args = parser.parse_args()
    require(platform.system() == "Darwin" and platform.machine() == "arm64", "requires Apple Silicon macOS")
    WORK.mkdir(parents=True, exist_ok=True)
    disks, kernel, provenance = inputs(args.store.resolve(strict=True))
    if args.expect_inputs:
        require(json.loads(args.expect_inputs.read_bytes()) == provenance, "kernel, SDK or image inputs have changed")
    with tempfile.TemporaryDirectory(dir=WORK, prefix="signed-") as staging:
        binary = build(Path(staging))
        if args.action == "check":
            print(json.dumps(provenance, indent=2))
            return
        args.evidence_dir.mkdir(parents=True, exist_ok=True)
        evidence = Path(tempfile.mkdtemp(dir=args.evidence_dir.resolve(), prefix="pod-evidence-"))
        print(f"Evidence in {evidence}", flush=True)
        (evidence / "inputs.json").write_text(json.dumps(provenance, indent=2) + "\n")
        result = run(binary, disks, kernel, evidence)
        result["binary_sha256"] = sha(binary.read_bytes())
        (evidence / "result.json").write_text(json.dumps(result, indent=2) + "\n")
        print(json.dumps(result, indent=2))


if __name__ == "__main__":
    # Let the supervisor reap its VZ process before the temporary disks are removed.
    def terminate(signum, _frame):
        raise SystemExit(128 + signum)

    signal.signal(signal.SIGTERM, terminate)
    main()

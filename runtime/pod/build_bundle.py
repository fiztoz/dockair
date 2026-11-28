"""Stage the relocatable macOS ARM64 pod host and its Linux ARM64 helpers."""
import argparse
import ctypes
import fcntl
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile

from build_manager import build_manager
from build_project_dns import build_project_dns
from build_supervisor import build_supervisor
from packaged_assets import EXECUTABLES, FILES, MANIFEST, digest, verify_bundle
from verify import ENTITLEMENTS, PACKAGE, WORK


def verify_executables(stage):
    supervisor = stage / "PodSupervisor"
    subprocess.run(["/usr/bin/lipo", supervisor, "-verify_arch", "arm64"], check=True)
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", supervisor], check=True)
    signature = subprocess.check_output(["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", supervisor],
                                        stderr=subprocess.DEVNULL)
    if plistlib.loads(signature) != ENTITLEMENTS:
        raise ValueError("PodSupervisor must have exactly the Apple virtualization entitlement")
    libraries = subprocess.check_output(["/usr/bin/otool", "-L", supervisor], text=True).splitlines()[1:]
    for library in libraries:
        if not library.strip().startswith(("/System/Library/", "/usr/lib/")):
            raise ValueError("PodSupervisor requires a non-system library: " + library.strip())
    for name in ("loop-manager", "project-dns"):
        with (stage / name).open("rb") as stream:
            header = stream.read(20)
        if header[:6] != b"\x7fELF\x02\x01" or header[16:20] != b"\x02\x00\xb7\x00":
            raise ValueError("Expected a Linux ARM64 executable: " + name)


def publish(stage, target):
    if not os.path.lexists(target):
        stage.rename(target)
        return
    # Only replace a complete, unmodified previous bundle. renamex_np swaps
    # directories atomically on macOS, so readers never see a partial update.
    verify_bundle(target)
    if (stage / MANIFEST).read_bytes() == (target / MANIFEST).read_bytes():
        return
    library = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    rename_swap = 0x00000002
    if library.renamex_np(os.fsencode(stage), os.fsencode(target), rename_swap) != 0:
        raise OSError(ctypes.get_errno(), "Could not atomically update pod bundle")


def build_bundle(target):
    target.parent.mkdir(parents=True, exist_ok=True)
    binaries = {"PodSupervisor": build_supervisor(), "loop-manager": build_manager(),
                "project-dns": build_project_dns()}
    with tempfile.TemporaryDirectory(prefix=".pod-stage-", dir=target.parent) as tmp:
        stage = Path(tmp) / "dockair-pod"
        stage.mkdir(mode=0o755)
        checksums = []
        for name in FILES:
            destination = stage / name
            shutil.copyfile(binaries.get(name, PACKAGE / name), destination)
            destination.chmod(0o755 if name in EXECUTABLES else 0o644)
            checksums.append(digest(destination) + "  " + name + "\n")
        manifest = stage / MANIFEST
        manifest.write_bytes("".join(checksums).encode("ascii"))
        manifest.chmod(0o644)
        verify_executables(stage)
        WORK.mkdir(parents=True, exist_ok=True)
        with (WORK / "bundle.lock").open("a+b") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            publish(stage, target)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=PACKAGE.parents[1] / "bin/dockair-pod")
    args = parser.parse_args()
    build_bundle(args.output.absolute())
    print(args.output)

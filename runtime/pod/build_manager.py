"""Build static ARM64 guest helpers for the opt-in pod supervisor."""
import fcntl
import hashlib
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile

from verify import PACKAGE, WORK


def private_directory(path):
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise RuntimeError("Expected a private guest helper cache directory: " + str(path))


def build_guest_helper(sources, cache_name, binary_name, feature):
    go = shutil.which("go")
    if not go:
        raise RuntimeError(feature + " requires Go 1.22 or later to build its ARM64 guest helper")
    base = Path(os.environ.get("DOCKAIR_POD_BUILD_DIR") or WORK)
    cache = base.resolve() / cache_name
    private_directory(cache)
    # The helper has no external dependencies. Ignore per-user Go env flags,
    # modules, toolchain downloads and any enclosing go.work.
    env = {key: os.environ[key] for key in ("PATH", "HOME", "TMPDIR") if key in os.environ}
    env.update(CGO_ENABLED="0", GOOS="linux", GOARCH="arm64", GOENV="off", GOWORK="off",
               GOTOOLCHAIN="local", GOPROXY="off", GOSUMDB="off", GOCACHE=str(cache / "go-build"),
               GOPATH=str(cache / "go-path"))
    recipe = hashlib.sha256()
    recipe.update(subprocess.check_output([go, "version"], cwd=sources, env=env))
    files = [Path(__file__), sources / "go.mod", *sorted(sources.glob("*.go"))]
    for path in files:
        if not path.name.endswith("_test.go"):
            recipe.update(path.name.encode() + b"\0" + path.read_bytes() + b"\0")
    dest = cache / recipe.hexdigest()
    private_directory(dest)
    binary = dest / binary_name
    with (cache / "build.lock").open("a+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        digest_file = cache / (dest.name + ".sha256")
        if binary.exists() and digest_file.exists():
            info = binary.lstat()
            if (stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and info.st_nlink == 1
                    and stat.S_IMODE(info.st_mode) == 0o500
                    and hashlib.sha256(binary.read_bytes()).hexdigest() == digest_file.read_text().strip()):
                return binary
        with tempfile.TemporaryDirectory(dir=cache) as tmp:
            built = Path(tmp) / binary_name
            subprocess.run([go, "build", "-mod=readonly", "-buildvcs=false", "-trimpath",
                            "-ldflags=-s -w -buildid=", "-o", built, "."],
                           cwd=sources, env=env, check=True, stdout=sys.stderr)
            payload = built.read_bytes()
            if payload[:6] != b"\x7fELF\x02\x01" or int.from_bytes(payload[18:20], "little") != 183:
                raise RuntimeError("Expected the helper to be a 64-bit little-endian ARM ELF executable")
            digest = Path(tmp) / "sha256"
            digest.write_text(hashlib.sha256(payload).hexdigest() + "\n")
            built.chmod(0o500)
            os.replace(built, binary)
            os.replace(digest, digest_file)
        return binary


def build_manager():
    return build_guest_helper(PACKAGE / "manager", "manager-cache", "loop-manager", "Live provider replacement")


if __name__ == "__main__":
    print(build_manager())

#!/usr/bin/env python3
"""Build a diagnostic one-process initramfs and its standalone macOS VZ driver."""
import argparse
import gzip
import hashlib
import os
from pathlib import Path
import stat
import subprocess

HERE = Path(__file__).resolve().parent
DEFAULT_OUTPUT = HERE.parents[2] / ".build/dockair-balloon/minimal"


def initramfs(executable):
    # Linux's newc initramfs format, fixed uid/gid/mode/inodes/timestamps, no
    # privileged mknod on the host. /dev/console supplies PID 1's initial fds.
    entries = [
        ("dev", stat.S_IFDIR | 0o755, b"", 0, 0),
        ("dev/console", stat.S_IFCHR | 0o600, b"", 5, 1),
        ("proc", stat.S_IFDIR | 0o755, b"", 0, 0),
        ("init", stat.S_IFREG | 0o755, executable, 0, 0),
        ("TRAILER!!!", 0, b"", 0, 0),
    ]
    archive = bytearray()
    for inode, (name, mode, contents, major, minor) in enumerate(entries, 1):
        path = name.encode() + b"\x00"
        fields = (inode, mode, 0, 0, 2 if stat.S_ISDIR(mode) else 1, 0,
                  len(contents), 0, 0, major, minor, len(path), 0)
        archive.extend(b"070701" + "".join(f"{v:08x}" for v in fields).encode() + path)
        archive.extend(b"\x00" * (-len(archive) % 4))
        archive.extend(contents)
        archive.extend(b"\x00" * (-len(archive) % 4))
    return gzip.compress(bytes(archive), compresslevel=9, mtime=0)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--track-working-set", action="store_true",
                        help="instrument the held allocation using the guest's pagemap and kpageflags")
    args = parser.parse_args()
    default = DEFAULT_OUTPUT.parent / "minimal-tracked" if args.track_working_set else DEFAULT_OUTPUT
    out = (args.output or default).resolve()
    out.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, GOOS="linux", GOARCH="arm64", CGO_ENABLED="0",
               GOTOOLCHAIN="local", GOENV="off", GOFLAGS="", GOPROXY="off",
               GO111MODULE="off", GOARM64="v8.0", GOCACHE=str(DEFAULT_OUTPUT / "go-cache"))
    init = out / "init"
    sources = [str(HERE / "init_linux.go")]
    tags = []
    if args.track_working_set:
        sources.append(str(HERE / "working_set_linux.go"))
        tags = ["-tags=dockair_track_working_set"]
    subprocess.run(["go", "build", *tags, "-trimpath", "-ldflags=-s -w -buildid=", "-o", str(init),
                    *sources], env=env, check=True)
    archive = out / "initramfs.cpio.gz"
    data = initramfs(init.read_bytes())
    archive.write_bytes(data)
    launcher = out / "minimal-vz"
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-O", "-module-cache-path", str(DEFAULT_OUTPUT / "modules"),
                    str(HERE / "MinimalVM.swift"), "-o", str(launcher)], check=True)
    entitlements = out / "minimal-vz.entitlements"
    entitlements.write_text("""<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>com.apple.security.virtualization</key><true/></dict></plist>
""")
    subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none", "--entitlements", str(entitlements),
                    "--identifier", "org.dockair.benchmark.minimal-vz", str(launcher)], check=True)
    subprocess.run(["codesign", "--verify", "--strict", str(launcher)], check=True)
    print(f"{archive} sha256:{hashlib.sha256(data).hexdigest()}")
    print(launcher)


if __name__ == "__main__":
    main()

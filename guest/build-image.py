#!/usr/bin/env python3
"""Build a separate, local linux/arm64 init OCI tar using the cached Apple 0.54.0 image."""
import argparse
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tarfile
import tempfile

STOCK = "sha256:ab76bf71fbedcbf67a54dc5f37b0acefd68b1ba090d93f752f8e27c9961a685c"
GUEST = Path(__file__).resolve().parent
OCI = "application/vnd.oci.image."


def digest(path):
    sha = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            sha.update(chunk)
    return "sha256:" + sha.hexdigest()


def encode(value):
    return json.dumps(value, separators=(",", ":"), sort_keys=True).encode()


def add(tar, name, size, fileobj, mode=0o644):
    info = tarfile.TarInfo(name)
    info.size = size
    info.mode = mode
    tar.addfile(info, fileobj)


def validate_vmexec(path):
    """The init image has no dynamic loader. Accept static AArch64 ELF or static PIE."""
    size = path.stat().st_size
    with path.open("rb") as f:
        header = f.read(64)
        if (len(header) != 64 or header[:7] != b"\x7fELF\x02\x01\x01"
                or header[7] not in (0, 3)):
            raise ValueError("vmexec must be a little-endian Linux ELF64 executable")
        kind, machine, version, entry, phoff = struct.unpack_from("<HHIQQ", header, 16)
        ehsize, phsize, phnum = struct.unpack_from("<HHH", header, 52)
        if (kind not in (2, 3) or machine != 183 or version != 1 or ehsize != 64
                or not entry or phoff < 64 or phsize != 56 or not phnum or phoff + phsize * phnum > size):
            raise ValueError("vmexec must have a valid AArch64 executable header")
        executable_entry = False
        for i in range(phnum):
            f.seek(phoff + i * phsize)
            typ, flags, offset, vaddr, _, filesz, _, _ = struct.unpack("<IIQQQQQQ", f.read(phsize))
            if filesz and offset + filesz > size:
                raise ValueError("vmexec contains a truncated segment")
            if typ == 3:  # PT_INTERP
                raise ValueError("vmexec needs a dynamic loader missing from the init image")
            if typ == 2:  # Static PIE may have PT_DYNAMIC for self-relocation.
                if filesz % 16:
                    raise ValueError("vmexec contains a malformed dynamic segment")
                f.seek(offset)
                for _ in range(filesz // 16):
                    tag, _ = struct.unpack("<qQ", f.read(16))
                    if tag == 0:
                        break
                    if tag == 1:  # DT_NEEDED
                        raise ValueError("vmexec needs a shared library missing from the init image")
            if typ == 1 and flags & 1 and vaddr <= entry < vaddr + filesz:  # PT_LOAD with PF_X
                executable_entry = True
        if not executable_entry:
            raise ValueError("vmexec entry point must be in a file-backed executable segment")


def build_tags(startup_detail, init_readahead_kib):
    if startup_detail:
        if init_readahead_kib is not None:
            raise ValueError("the startup diagnostic selects read-ahead at boot")
        return ["-tags=dockair_startup_detail"]
    if init_readahead_kib == "kernel":
        return []
    if init_readahead_kib in (None, "16"):
        return ["-tags=dockair_init_readahead_16"]
    raise ValueError("init-disk read-ahead must be 'kernel' or '16'")


def build(blobs, output, work, startup_detail=False, vmexec=None, init_readahead_kib=None, bind_ownership=False):
    tags = build_tags(startup_detail, init_readahead_kib)
    if vmexec is not None:
        if not vmexec.is_file():
            raise ValueError("vmexec must be a regular file")
        replacement = work / "vmexec"
        shutil.copyfile(vmexec, replacement)
        validate_vmexec(replacement)
        vmexec = replacement

    def verified(ref):
        file = blobs / ref.split(":")[1]
        if digest(file) != ref:
            raise ValueError("stock content digest mismatch: " + ref)
        return file

    index = json.loads(verified(STOCK).read_bytes())
    descriptor, = index["manifests"]
    manifest = json.loads(verified(descriptor["digest"]).read_bytes())
    config = json.loads(verified(manifest["config"]["digest"]).read_bytes())
    layer, = manifest["layers"]
    base_layer = verified(layer["digest"])
    binary = work / "dockair-guest"
    def build_guest(target, package, directory, build_tags=()):
        subprocess.run(["go", "build", *build_tags, "-mod=readonly", "-trimpath", "-buildvcs=false",
                        "-ldflags=-s -w -buildid=", "-o", target, package], check=True, cwd=directory,
                       env={**os.environ, "GOOS": "linux", "GOARCH": "arm64", "CGO_ENABLED": "0",
                            "GOTOOLCHAIN": "go1.27.4", "GOFLAGS": ""})
    build_guest(binary, ".", GUEST, tags)
    tag = "localhost/dockair/vminit:0.54.0-sync-" + digest(binary)[7:19]
    if vmexec is not None:
        tag += "-vmexec-" + digest(vmexec)[7:19]
    if bind_ownership:
        launcher, daemon = work / "ownership-vmexec", work / "dockair-bindfs"
        build_guest(launcher, "./cmd/ownership-vmexec", GUEST)
        build_guest(daemon, ".", GUEST / "ownership")
        licenses = {}
        for module, name in (("github.com/hanwen/go-fuse/v2", "go-fuse-LICENSE"), ("golang.org/x/sys", "x-sys-LICENSE")):
            path = subprocess.check_output(["go", "list", "-mod=readonly", "-m", "-f", "{{.Dir}}", module],
                                           cwd=GUEST / "ownership", text=True,
                                           env={**os.environ, "GOTOOLCHAIN": "go1.27.4", "GOFLAGS": ""}).strip()
            licenses[name] = (Path(path) / "LICENSE").read_bytes()
        recipe = hashlib.sha256((digest(launcher) + digest(daemon)).encode())
        for name, data in licenses.items():
            recipe.update(name.encode() + b"\0" + data)
        tag += "-bind-ownership-" + recipe.hexdigest()[:12]
        config.setdefault("config", {}).setdefault("Labels", {})["io.dockair.guest.bind-ownership"] = "1"
    raw = work / "rootfs.tar"
    with tarfile.open(base_layer, "r:gz") as source, tarfile.open(raw, "w") as dest:
        replaced = False
        replaced_vmexec = False
        for member in source:
            name = member.name.removeprefix("./")
            if bind_ownership and name in ("sbin/vmexec.stock", "sbin/dockair-bindfs"):
                raise ValueError("stock image already has an ownership helper")
            if name == "sbin/vmexec" and (vmexec is not None or bind_ownership):
                if replaced_vmexec or not member.isfile() or member.mode != 0o755 or member.uid or member.gid:
                    raise ValueError("expected one root-owned executable at /sbin/vmexec")
                if bind_ownership:
                    member.name = "sbin/vmexec.stock"
                    member.pax_headers.pop("path", None)
                if vmexec is not None:
                    member.size = vmexec.stat().st_size
                    member.pax_headers.pop("size", None)
                with (vmexec.open("rb") if vmexec is not None else source.extractfile(member)) as f:
                    dest.addfile(member, f)
                replaced_vmexec = True
                continue
            content = source.extractfile(member) if member.isfile() else None
            if name == "sbin/vminitd":
                member.name = "sbin/vminitd.stock"
                member.pax_headers.pop("path", None)
                replaced = True
            dest.addfile(member, content)
        if not replaced:
            raise ValueError("stock init is missing")
        if (vmexec is not None or bind_ownership) and not replaced_vmexec:
            raise ValueError("stock vmexec is missing")
        with binary.open("rb") as f:
            add(dest, "sbin/vminitd", binary.stat().st_size, f, 0o755)
        if bind_ownership:
            for path, name in ((launcher, "sbin/vmexec"), (daemon, "sbin/dockair-bindfs")):
                with path.open("rb") as f:
                    add(dest, name, path.stat().st_size, f, 0o755)
            for directory in ("usr", "usr/share", "usr/share/licenses", "usr/share/licenses/dockair-bindfs"):
                info = tarfile.TarInfo(directory)
                info.type, info.mode = tarfile.DIRTYPE, 0o755
                dest.addfile(info)
            for name, data in licenses.items():
                add(dest, "usr/share/licenses/dockair-bindfs/" + name, len(data), io.BytesIO(data))
    compressed = work / "rootfs.tar.gz"
    with raw.open("rb") as f, compressed.open("wb") as out:
        with gzip.GzipFile(filename="", fileobj=out, mode="wb", mtime=0, compresslevel=3) as gz:
            shutil.copyfileobj(f, gz)
    config["rootfs"] = {"type": "layers", "diff_ids": [digest(raw)]}
    files = {}

    def blob(file, media):
        key = digest(file)
        files["blobs/sha256/" + key[7:]] = file
        return {"mediaType": OCI + media, "digest": key, "size": file.stat().st_size}

    config_file = work / "config.json"
    config_file.write_bytes(encode(config))
    manifest["config"] = blob(config_file, "config.v1+json")
    manifest["layers"] = [blob(compressed, "layer.v1.tar+gzip")]
    manifest_file = work / "manifest.json"
    manifest_file.write_bytes(encode(manifest))
    desc = blob(manifest_file, "manifest.v1+json")
    desc["platform"] = descriptor["platform"]
    desc["annotations"] = {k: tag for k in ("org.opencontainers.image.ref.name", "io.containerd.image.name",
                                            "com.apple.containerization.image.name")}
    artifact = work / "image.tar"
    with tarfile.open(artifact, "w") as tar:
        for name, data in [("oci-layout", encode({"imageLayoutVersion": "1.0.0"})),
                           ("index.json", encode({"schemaVersion": 2, "manifests": [desc]}))]:
            add(tar, name, len(data), io.BytesIO(data))
        for name, file in sorted(files.items()):
            with file.open("rb") as f:
                add(tar, name, file.stat().st_size, f)
    artifact.replace(output)
    print(f"{tag}\n{output}\n{desc['digest']}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--blobs", type=Path, default=Path.home() /
                        "Library/Application Support/com.apple.container/content/blobs/sha256")
    parser.add_argument("--output", type=Path)
    policy = parser.add_mutually_exclusive_group()
    policy.add_argument("--startup-detail", action="store_true",
                        help="build a diagnostic-only init image with read-only startup memory reporting")
    policy.add_argument("--init-readahead-kib", choices=["kernel", "16"],
                        help="select init-disk read-ahead for the regular opt-in guest (default: 16 KiB)")
    parser.add_argument("--vmexec", type=Path,
                        help="replace /sbin/vmexec in the opt-in image with a static Linux arm64 executable")
    parser.add_argument("--bind-ownership", action="store_true",
                        help="include Linux ownership and permissions on host directory binds")
    args = parser.parse_args()
    if (args.vmexec is not None or args.bind_ownership) and args.output is None:
        parser.error("--vmexec and --bind-ownership require an explicit --output")
    if args.output is None:
        args.output = GUEST.parent / ".build/guest/vminit-sync.tar"
    args.output = args.output.absolute()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.output.parent) as tmp:
        build(args.blobs, args.output, Path(tmp), startup_detail=args.startup_detail, vmexec=args.vmexec,
              init_readahead_kib=args.init_readahead_kib, bind_ownership=args.bind_ownership)

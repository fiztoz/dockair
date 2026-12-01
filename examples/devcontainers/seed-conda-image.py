#!/usr/bin/env python3
"""Seed one public Dev Containers conda base into Apple Container's image store.

Requires ORAS 1.4, Apple Container, and enough disk for the layout, tar and
native image. Transfers are pinned after resolving the tag and use HTTP/1.1.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

REFS = {
    name: f"mcr.microsoft.com/devcontainers/{name}:1-3"
    for name in ("anaconda", "miniconda")
}
INDEX_TYPES = {
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
}
MANIFEST_TYPES = {
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
}
DIGEST = re.compile(r"sha256:[0-9a-f]{64}\Z")


def digest(data):
    return "sha256:" + hashlib.sha256(data).hexdigest()


def arm64_manifest(index):
    candidates = []
    for descriptor in index["manifests"]:
        platform = descriptor.get("platform", {})
        if (platform.get("os"), platform.get("architecture")) == ("linux", "arm64"):
            candidates.append(descriptor)
    if len(candidates) != 1 or candidates[0]["mediaType"] not in MANIFEST_TYPES:
        raise ValueError("expected one linux/arm64 image manifest")
    return candidates[0]


def package_layout(layout: Path, index_bytes: bytes, reference: str, archive: Path) -> str:
    """Verify selected content and archive it with the original upstream index root."""
    layout, archive = Path(layout), Path(archive)
    if reference not in REFS.values():
        raise ValueError("unsupported reference")
    index = json.loads(index_bytes)
    child = arm64_manifest(index)
    if not DIGEST.fullmatch(child["digest"]):
        raise ValueError("expected a SHA-256 manifest digest")
    # ORAS verifies each blob during transfer. Tie the downloaded manifest to
    # the ARM64 entry in the exact upstream index that Apple's loader will use.
    manifest = (layout / "blobs" / "sha256" / child["digest"][7:]).read_bytes()
    if len(manifest) != child["size"] or digest(manifest) != child["digest"]:
        raise ValueError("the copied ARM64 manifest differs from the upstream index")
    root_digest = digest(index_bytes)
    blob_dir = layout / "blobs" / "sha256"
    (blob_dir / root_digest[7:]).write_bytes(index_bytes)
    annotations = {
        key: reference for key in (
            "org.opencontainers.image.ref.name",
            "io.containerd.image.name",
            "com.apple.containerization.image.name",
        )
    }
    descriptor = {
        "mediaType": index["mediaType"],
        "digest": root_digest,
        "size": len(index_bytes),
        "annotations": annotations,
    }
    (layout / "oci-layout").write_text('{"imageLayoutVersion":"1.0.0"}')
    index_document = {"schemaVersion": 2, "manifests": [descriptor]}
    (layout / "index.json").write_text(json.dumps(index_document))
    with tarfile.open(archive, "w") as tar:
        for name in ("oci-layout", "index.json", "blobs"):
            tar.add(layout / name, arcname=name, recursive=True)
    return root_digest


RANGE_SIZE = 32 * 1024 * 1024
LARGE_LAYER = 2 * 1024 * 1024 * 1024


def download_large_layer(repo, descriptor, layout, scratch):
    """Fetch bounded HTTPS ranges and publish only the verified complete blob."""
    size, blob_digest = descriptor["size"], descriptor["digest"]
    if not isinstance(size, int) or size <= 0 or not DIGEST.fullmatch(blob_digest):
        raise ValueError("invalid layer descriptor")
    host, path = repo.split("/", 1)
    if host != "mcr.microsoft.com":
        raise ValueError("unsupported registry")
    url = f"https://{host}/v2/{path}/blobs/{blob_digest}"
    ranges = [(start, min(start + RANGE_SIZE, size) - 1)
              for start in range(0, size, RANGE_SIZE)]
    parts = scratch / blob_digest[7:]
    parts.mkdir()

    def fetch(item):
        number, (start, end) = item
        body = parts / f"{number}.part"
        response = subprocess.check_output([
            "curl", "--silent", "--show-error", "--fail", "--location",
            "--http1.1", "--proto", "=https", "--proto-redir", "=https",
            "--max-time", "600", "--retry", "2", "--range", f"{start}-{end}",
            "--max-filesize", str(end - start + 1), "--output", str(body),
            "--write-out", "%{http_code} %header{content-range}", url,
        ], text=True)
        if response.strip() != f"206 bytes {start}-{end}/{size}":
            raise ValueError("range response has an unexpected status or Content-Range")
        if body.stat().st_size != end - start + 1:
            raise ValueError("range response has an unexpected size")
        return body

    assembled = parts / "assembled"
    hasher = hashlib.sha256()
    with ThreadPoolExecutor(max_workers=6) as pool, assembled.open("wb") as output:
        for part in pool.map(fetch, enumerate(ranges)):
            with part.open("rb") as source:
                while chunk := source.read(1024 * 1024):
                    hasher.update(chunk)
                    output.write(chunk)
            part.unlink()
            copied = output.tell()
            if copied == size or copied % (256 * 1024**2) == 0:
                print(f"Downloaded {copied / 1024**2:.0f} of {size / 1024**2:.0f} MiB", flush=True)
    if assembled.stat().st_size != size or "sha256:" + hasher.hexdigest() != blob_digest:
        raise ValueError("downloaded layer does not match its digest")
    destination = layout / "blobs" / "sha256"
    destination.mkdir(parents=True, exist_ok=True)
    assembled.replace(destination / blob_digest[7:])
    shutil.rmtree(parts)


def ensure_tag_safe(reference, expected):
    result = subprocess.check_output(["container", "image", "list", "--format", "json"])
    for image in json.loads(result):
        config = image["configuration"]
        if config["name"] == reference:
            if config["descriptor"]["digest"] != expected:
                raise ValueError(f"local tag already points to another digest: {reference}")
            return any(
                variant["config"]["os"] == "linux" and variant["config"]["architecture"] == "arm64"
                for variant in image["variants"]
            )
    return False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image", choices=sorted(REFS))
    args = parser.parse_args()
    reference = REFS[args.image]
    repo = reference.rsplit(":", 1)[0]
    with tempfile.TemporaryDirectory(prefix="dockair-conda-seed-") as tmp:
        root = Path(tmp)
        config = root / "registry.json"
        config.write_text('{"auths":{}}')
        env = os.environ.copy()
        env["GODEBUG"] = (env.get("GODEBUG", "") + ",http2client=0").lstrip(",")
        common = ["--registry-config", str(config)]
        raw = root / "index.raw"
        desc_output = subprocess.check_output(
            ["oras", "manifest", "fetch", "--descriptor", *common, reference],
            env=env,
        )
        descriptor = json.loads(desc_output)
        if descriptor.get("mediaType") not in INDEX_TYPES or not DIGEST.fullmatch(descriptor["digest"]):
            raise ValueError("tag did not resolve to an image index")
        pinned = repo + "@" + descriptor["digest"]
        subprocess.run(["oras", "manifest", "fetch", "--output", str(raw), *common, pinned], env=env, check=True)
        index_bytes = raw.read_bytes()
        if len(index_bytes) != descriptor["size"] or digest(index_bytes) != descriptor["digest"]:
            raise ValueError("upstream index bytes differ from resolved descriptor")
        child = arm64_manifest(json.loads(index_bytes))
        if ensure_tag_safe(reference, descriptor["digest"]):
            print(f"Already present: {reference} @ {descriptor['digest']}")
            return
        layout = root / "layout"
        layout.mkdir()
        (layout / "oci-layout").write_text('{"imageLayoutVersion":"1.0.0"}')
        (layout / "index.json").write_text('{"schemaVersion":2,"manifests":[]}')
        child_file = root / "manifest.raw"
        subprocess.run([
            "oras", "manifest", "fetch", "--output", str(child_file), *common,
            repo + "@" + child["digest"],
        ], env=env, check=True)
        child_bytes = child_file.read_bytes()
        if len(child_bytes) != child["size"] or digest(child_bytes) != child["digest"]:
            raise ValueError("ARM64 manifest differs from its descriptor")
        for layer in json.loads(child_bytes)["layers"]:
            if layer["size"] >= LARGE_LAYER:
                print(f"Fetching large layer {layer['digest']} in HTTP/1.1 ranges")
                download_large_layer(repo, layer, layout, root)
        subprocess.run([
            "oras", "cp", "--concurrency", "3", "--to-oci-layout",
            "--from-registry-config", str(config),
            repo + "@" + child["digest"], str(layout) + ":seed",
        ], env=env, check=True)
        archive = root / "image.tar"
        if package_layout(layout, index_bytes, reference, archive) != descriptor["digest"]:
            raise ValueError("packaged index digest changed")
        if ensure_tag_safe(reference, descriptor["digest"]):
            print("Image appeared during transfer; no load needed")
            return
        subprocess.run(["container", "image", "load", "--input", str(archive)], check=True)
        if not ensure_tag_safe(reference, descriptor["digest"]):
            raise ValueError("native load did not create the expected tag")
        print(f"Loaded {reference} @ {descriptor['digest']}")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, TypeError, OSError, subprocess.CalledProcessError) as error:
        print(f"seed-conda-image: {error}", file=sys.stderr)
        sys.exit(1)

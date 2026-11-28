"""Verify both managed Docker driver registry-cache directions against a separate Apple worker."""
import hashlib
import json
import re
import urllib.error
import uuid


CACHE_CONFIG = "application/vnd.buildkit.cacheconfig.v0"
MANIFEST = "application/vnd.oci.image.manifest.v1+json"


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def digest(data):
    return "sha256:" + hashlib.sha256(data).hexdigest()


def checked_blob(desc, data):
    check(desc["size"] == len(data) and digest(data) == desc["digest"], "cache blob failed descriptor verification")
    return data


def blob_path(layout, desc):
    check(re.fullmatch(r"sha256:[0-9a-f]{64}", desc["digest"]), "invalid cache digest")
    return layout / "blobs" / "sha256" / desc["digest"][7:]


def verify(work, context, token, control, cli, managed, prefix, remote_socket):
    independent = "cache-source-" + token
    cli("buildx", "create", "--name", independent, "--driver", "remote", "unix://" + remote_socket)
    inspection = [" ".join(row.split()) for row in cli("buildx", "inspect", independent).splitlines()]
    check("Driver: remote" in inspection and "Endpoint: unix://" + remote_socket in inspection,
          "independent worker is not on the expected remote socket")

    def build(builder, destination, revision, *options):
        output = work / destination
        cli("buildx", "build", "--builder", builder, "--platform", "linux/arm64", "--network", "none",
            "--provenance=false", "--progress", "plain", "--output", "type=local,dest=" + str(output),
            *options, str(context))
        words = (output / "proof").read_text().split()
        check(len(words) == 2 and words[0] == revision, "unexpected cache proof revision")
        return uuid.UUID(words[1])

    # Only the independent worker has executed this fresh revision or seen the resulting UUID.
    source = work / "source-cache"
    original = build(independent, "source-out", token, "--cache-to",
                     "type=local,mode=max,image-manifest=true,dest=" + str(source))
    entries = json.loads((source / "index.json").read_bytes())["manifests"]
    check(len(entries) == 1 and entries[0]["mediaType"] == MANIFEST, "expected a single OCI cache manifest")
    entry = entries[0]
    raw = checked_blob(entry, blob_path(source, entry).read_bytes())
    manifest = json.loads(raw)
    check(manifest["config"]["mediaType"] == CACHE_CONFIG and manifest["layers"], "missing independent cache graph")
    for desc in [manifest["config"], *manifest["layers"]]:
        control.upload_blob(checked_blob(desc, blob_path(source, desc).read_bytes()))
    control.write_manifest("seed-cache", MANIFEST, raw)
    check(control.read_manifest("seed-cache")[2] == entry["digest"], "registry changed the seeded cache manifest")
    restored = build(managed, "managed-import", token, "--cache-from", "type=registry,ref=" + prefix + "seed-cache")
    check(restored == original, "managed Docker driver re-executed the independent worker's RUN")

    # The source worker has never seen this edit. The managed driver's new cache tag must carry the new output.
    revision = token + "-managed"
    (context / "revision").write_text(revision)
    try:
        control.read_manifest("managed-cache")
    except urllib.error.HTTPError as error:
        check(error.code == 404, "cannot determine whether managed cache tag exists")
    else:
        raise RuntimeError("managed cache tag already exists")
    generated = build(managed, "managed-export", revision, "--cache-to",
                      "type=registry,mode=max,image-manifest=true,ref=" + prefix + "managed-cache")
    check(generated != original, "changing a COPY input must re-execute the RUN")
    raw, media, remote_digest = control.read_manifest("managed-cache")
    check(media == MANIFEST and remote_digest != entry["digest"], "managed cache manifest did not change")
    generated_manifest = json.loads(raw)
    config = generated_manifest["config"]
    layers = generated_manifest["layers"]
    check(config["mediaType"] == CACHE_CONFIG and layers, "missing managed registry cache records or layers")
    check({layer["digest"] for layer in layers} - {layer["digest"] for layer in manifest["layers"]},
          "managed cache has no independently produced layer")
    # Transfer the verified registry bytes to the networkless worker in an OCI layout with no source cache blobs.
    recovered = work / "from-registry"
    (recovered / "blobs" / "sha256").mkdir(parents=True)
    root = {"mediaType": media, "digest": remote_digest, "size": len(raw)}
    blob_path(recovered, root).write_bytes(checked_blob(root, raw))
    for desc in [config, *layers]:
        with control.request("GET", control.path + "/blobs/" + desc["digest"]) as response:
            data = checked_blob(desc, response.read())
        blob_path(recovered, desc).write_bytes(data)
    records = json.loads(blob_path(recovered, config).read_bytes())["records"]
    check(records, "managed registry cache config contains no build records")
    (recovered / "oci-layout").write_text(json.dumps({"imageLayoutVersion": "1.0.0"}))
    (recovered / "index.json").write_text(json.dumps({"schemaVersion": 2, "manifests": [root]}))
    returned = build(independent, "independent-import", revision, "--cache-from",
                     "type=local,src=" + str(recovered) + ",digest=" + remote_digest)
    check(returned == generated, "registry-exported Docker driver cache failed on the independent worker")
    uncached = build(independent, "no-cache", revision, "--no-cache")
    check(uncached not in (generated, original), "uncached control unexpectedly reused an earlier RUN")
    print(f"Independent UUID {original}; managed Docker driver registry import {restored}.", flush=True)
    print(f"Managed Docker driver registry export {remote_digest}: {len(records)} cache records, {len(layers)} layers.", flush=True)
    print(f"Managed UUID {generated}; independent import {returned}; --no-cache control {uncached}.", flush=True)

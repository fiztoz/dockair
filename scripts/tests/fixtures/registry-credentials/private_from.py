"""Exercise an actual cold Dockerfile FROM through the managed Buildx Docker driver."""
import gzip
import secrets


def verify(work, context, control, cli, builder, prefix, registry, login, registry_reads, inspect_status):
    require, compact, digest = (registry[key] for key in ("require", "compact", "digest"))
    media = registry["OCI"]
    tagged = prefix + "private-base"
    marker = secrets.token_bytes(32)
    layer = registry["tar"]({"base-proof": marker})

    def upload(kind, data):
        control.upload_blob(data)
        return {"mediaType": media + kind, "digest": digest(data), "size": len(data)}

    config = upload("config.v1+json", compact({
        "architecture": "arm64", "os": "linux", "config": {},
        "rootfs": {"type": "layers", "diff_ids": [digest(layer)]},
    }))
    packed = upload("layer.v1.tar+gzip", gzip.compress(layer, mtime=0))
    manifest = compact({"schemaVersion": 2, "mediaType": media + "manifest.v1+json",
                        "config": config, "layers": [packed]})
    control.write_manifest("private-base", media + "manifest.v1+json", manifest)
    manifest_id = digest(manifest)
    require(control.read_manifest("private-base")[2] == manifest_id, "registry base digest mismatch")
    require(inspect_status(tagged) == 404, "private base already exists in the native image store")
    # The registry alone supplies base-proof. The client sends just this Dockerfile and a different file.
    context.mkdir(exist_ok=True)
    require(not any(context.iterdir()), "expected an empty private build context")
    extra = secrets.token_bytes(32)
    (context / "derived-proof").write_bytes(extra)
    (context / "Dockerfile").write_text("ARG BASE\nFROM ${BASE}\nCOPY derived-proof /derived-proof\n")

    def solve(ref, name, success=True):
        return cli("buildx", "build", "--builder", builder, "--platform=linux/arm64", "--pull", "--no-cache",
                   "--network=none", "--provenance=false", "--progress=plain", "--build-arg", "BASE=" + ref,
                   "--output", "type=local,dest=" + str(work / name), str(context), success=success)

    prior = len(registry_reads())
    denied = solve(tagged, "denied", success=False).lower()
    require("401" in denied or "unauthorized" in denied, "missing registry authentication failure: " + denied[-1000:])
    tag_path = control.path + "/manifests/private-base"
    require(any(row in (f"HEAD false {tag_path}", f"GET false {tag_path}") for row in registry_reads()[prior:]),
            "anonymous build did not attempt this registry manifest")
    require(not (work / "denied" / "base-proof").exists(), "anonymous solve returned private base content")
    login()
    prior = len(registry_reads())
    solve(tagged, "tagged")
    reads = registry_reads()[prior:]
    require(any(row in (f"HEAD true {tag_path}", f"GET true {tag_path}") for row in reads),
            "authenticated solve did not resolve the private tag")
    require("GET true " + control.path + "/blobs/" + packed["digest"] in reads,
            "managed worker did not download the private layer")
    pinned = tagged + "@" + manifest_id
    solve(pinned, "pinned")
    for name in ("tagged", "pinned"):
        output = work / name
        require({entry.name for entry in output.iterdir()} == {"base-proof", "derived-proof"},
                "unexpected files in the derived root filesystem")
        require((output / "base-proof").read_bytes() == marker and (output / "derived-proof").read_bytes() == extra,
                "derived filesystem did not match the private base and client inputs")
    require(inspect_status(tagged) == 404, "a local filesystem export installed the private base under its source tag")
    print("Managed Docker driver rejected the anonymous base manifest. After helper login, the worker fetched "
          f"layer {packed['digest']} and both tagged and digest-pinned FROM exported the expected files. "
          f"Private manifest {manifest_id}.", flush=True)

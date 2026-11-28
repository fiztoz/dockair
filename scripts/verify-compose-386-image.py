"""Read the saved image from Docker Compose's build-test/platforms fixture."""

import argparse
import hashlib
import io
import json
import struct
import tarfile


def require(condition, message):
    if not condition:
        raise ValueError(message)


def verify(archive, expected_root):
    with tarfile.open(archive) as layout:
        def blob(descriptor):
            algorithm, digest = descriptor["digest"].split(":", 1)
            require(algorithm == "sha256" and len(digest) == 64, "Unexpected OCI digest")
            entry = layout.getmember("blobs/sha256/" + digest)
            require(entry.isfile() and entry.size == descriptor["size"] <= 32 << 20, "Unexpected fixture blob size")
            data = layout.extractfile(entry).read()
            require(hashlib.sha256(data).hexdigest() == digest, "Image blob digest mismatch")
            return data

        root, = json.load(layout.extractfile("index.json"))["manifests"]
        require(root["digest"] == expected_root, "Saved image differs from the inspected tag")
        descriptor = root
        manifest = json.loads(blob(root))
        while "manifests" in manifest:
            descriptor, = [m for m in manifest["manifests"]
                           if m.get("annotations", {}).get("vnd.docker.reference.type") != "attestation-manifest"]
            if "platform" in descriptor:
                require((descriptor["platform"]["os"], descriptor["platform"]["architecture"]) == ("linux", "386"),
                        "Wrong platform in the image index")
            manifest = json.loads(blob(descriptor))
        config = json.loads(blob(manifest["config"]))
        require((config["os"], config["architecture"]) == ("linux", "386"), "Wrong image configuration platform")
        # Apply layer whiteouts before additions in the same layer. Only two small pieces of the rootfs are needed.
        contents = {}
        for layer in manifest["layers"]:
            with tarfile.open(fileobj=io.BytesIO(blob(layer))) as files:
                entries = {member.name.removeprefix("./").strip("/"): member for member in files}
                for path, size in (("log", 256), ("bin/busybox", 20)):
                    parts = path.split("/")
                    prefix = ""
                    for part in parts:
                        if prefix + ".wh." + part in entries or prefix + ".wh..wh..opq" in entries:
                            contents.pop(path, None)
                        prefix += part + "/"
                    if path in entries:
                        entry = entries[path]
                        require(entry.isfile(), "Expected a regular " + path)
                        contents[path] = files.extractfile(entry).read(size)
        message = contents["log"].decode()
        require(message == "I am building for linux/386, running on linux/arm64\n", "Unexpected build-stage /log")
        header = contents["bin/busybox"]
        require(header[:6] == b"\x7fELF\x01\x01" and struct.unpack_from("<H", header, 18)[0] == 3,
                "Expected a 32-bit x86 BusyBox from the final Alpine base")
        return {"root": root["digest"], "manifest": descriptor["digest"], "platform": "linux/386",
                "busybox": "ELF32 EM_386", "log": message.strip()}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive")
    parser.add_argument("image_id")
    args = parser.parse_args()
    print(json.dumps(verify(args.archive, args.image_id)))

"""Verify the two-platform scratch fixture without extracting files onto the host."""

import hashlib
import io
import json
from pathlib import Path
import struct
import sys
import tarfile


def require(condition, message):
    if not condition:
        raise ValueError(message)


def verify(archive, tag, token, context, provenance=False):
    digests = []
    with tarfile.open(archive) as layout:
        def blob(descriptor):
            digest = descriptor["digest"]
            algorithm, value = digest.split(":", 1)
            require(algorithm == "sha256" and len(value) == 64, "invalid descriptor")
            member = layout.getmember("blobs/sha256/" + value)
            require(member.isfile() and member.size == descriptor["size"] <= 16 << 20, digest)
            data = layout.extractfile(member).read()
            require(hashlib.sha256(data).hexdigest() == value, "digest mismatch: " + digest)
            return data

        roots = json.load(layout.extractfile("index.json"))["manifests"]
        require(len(roots) == 1, "expected one named root index")
        root = roots[0]
        names = root.get("annotations", {})
        actual = next((names[k] for k in (
            "com.apple.containerization.image.name", "io.containerd.image.name",
            "org.opencontainers.image.ref.name") if k in names), None)
        require(actual == tag, "unexpected exported name: " + str(actual))
        digests.append(root["digest"])
        manifests = json.loads(blob(root))["manifests"]
        architectures = set()
        attested = set()
        runnable = set()
        for descriptor in manifests:
            platform = descriptor["platform"]
            if platform == {"os": "unknown", "architecture": "unknown"}:
                annotations = descriptor.get("annotations", {})
                require(provenance and annotations.get("vnd.docker.reference.type") == "attestation-manifest",
                        "unexpected attestation manifest")
                subject = annotations["vnd.docker.reference.digest"]
                manifest = json.loads(blob(descriptor))
                blob(manifest["config"])
                statements = [json.loads(blob(layer)) for layer in manifest["layers"]
                              if layer["mediaType"] == "application/vnd.in-toto+json"]
                require(any(statement["predicateType"].startswith("https://slsa.dev/provenance/")
                            and any("sha256:" + item["digest"]["sha256"] == subject for item in statement["subject"])
                            for statement in statements), "missing provenance for " + subject)
                attested.add(subject)
                continue
            arch = platform["architecture"]
            require(platform["os"] == "linux" and arch in ("arm64", "amd64"), str(platform))
            require(arch not in architectures, "duplicate architecture: " + arch)
            architectures.add(arch)
            digests.append(descriptor["digest"])
            runnable.add(descriptor["digest"])
            manifest = json.loads(blob(descriptor))
            config = json.loads(blob(manifest["config"]))
            require((config["os"], config["architecture"]) == ("linux", arch), arch)
            require(config["config"]["Labels"]["com.dockair.matrix"] == token, "wrong fixture")
            require(config["config"]["Entrypoint"] == ["/probe"], "wrong entrypoint")
            require(len(manifest["layers"]) == 1, "expected one scratch image layer")
            with tarfile.open(fileobj=io.BytesIO(blob(manifest["layers"][0])), mode="r:*") as layer:
                files = [m for m in layer.getmembers() if m.isfile()]
                require(len(files) == 1 and files[0].name.removeprefix("./") == "probe", "unexpected root filesystem")
                require(files[0].size <= 8 << 20 and files[0].mode & 0o111, "expected executable")
                binary = layer.extractfile(files[0]).read()
                require(binary == (context / ("probe-" + arch)).read_bytes(), "wrong binary for " + arch)
                require(binary[:6] == b"\x7fELF\x02\x01", "expected little-endian ELF64")
                machine = struct.unpack_from("<H", binary, 18)[0]
                require(machine == {"arm64": 183, "amd64": 62}[arch], "wrong ELF machine for " + arch)
        require(architectures == {"arm64", "amd64"}, str(architectures))
        if provenance:
            require(attested == runnable, "expected provenance for both runnable manifests")
    return digests


if __name__ == "__main__":
    print(json.dumps(verify(sys.argv[1], sys.argv[2], sys.argv[3], Path(sys.argv[4]), "--provenance" in sys.argv[5:])))

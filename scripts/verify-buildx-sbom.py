"""Check the two-platform Syft fixture in the OCI archive returned by docker image save."""

import hashlib
import io
import json
import re
import tarfile
from argparse import ArgumentParser


def require(ok, message):
    if not ok:
        raise ValueError(message)


def verify(archive, digest, token, max_provenance=False):
    reports = {}
    runnable = {}
    attestations = {}
    with tarfile.open(archive) as layout:
        def blob(descriptor):
            key = descriptor["digest"]
            require(re.fullmatch(r"sha256:[0-9a-f]{64}", key), "invalid digest")
            member = layout.getmember("blobs/sha256/" + key[7:])
            require(member.isfile() and member.size == descriptor["size"] <= 16 << 20, key)
            data = layout.extractfile(member).read()
            require(hashlib.sha256(data).hexdigest() == key[7:], "wrong bytes for " + key)
            return data

        roots = json.load(layout.extractfile("index.json"))["manifests"]
        require(len(roots) == 1 and roots[0]["digest"] == digest, "wrong saved index")
        for descriptor in json.loads(blob(roots[0]))["manifests"]:
            manifest = json.loads(blob(descriptor))
            config = json.loads(blob(manifest["config"]))
            platform = descriptor["platform"]
            if platform["os"] == "unknown":
                annotations = descriptor["annotations"]
                subject = annotations["vnd.docker.reference.digest"]
                require(platform["architecture"] == "unknown" and
                        annotations["vnd.docker.reference.type"] == "attestation-manifest" and
                        subject not in attestations, "unexpected attestation manifest")
                if "subject" in manifest:
                    require(manifest["subject"]["digest"] == subject, "wrong OCI artifact subject")
                statements = {}
                for layer in manifest["layers"]:
                    require(layer["mediaType"] == "application/vnd.in-toto+json", "expected an in-toto layer")
                    statement = json.loads(blob(layer))
                    kind = statement["predicateType"]
                    require(statement["_type"] in ("https://in-toto.io/Statement/v0.1", "https://in-toto.io/Statement/v1"),
                            "invalid in-toto statement type")
                    require(kind == layer.get("annotations", {}).get("in-toto.io/predicate-type", kind),
                            "predicate annotation mismatch")
                    require(any(s["digest"].get("sha256") == subject[7:] for s in statement["subject"]),
                            "in-toto subject does not match runnable image")
                    require(kind not in statements, "duplicate " + kind)
                    statements[kind] = (layer["digest"], statement["predicate"])
                attestations[subject] = statements
                continue

            arch = platform["architecture"]
            require(platform["os"] == "linux" and arch in ("arm64", "amd64") and arch not in runnable,
                    "unexpected runnable platform")
            require((config["os"], config["architecture"]) == ("linux", arch) and
                    config["config"]["Labels"]["test.dockair.sbom"] == token, "wrong image configuration")
            require(len(manifest["layers"]) == 1, "expected one scratch image layer")
            name = "dockair-sbom-" + token + "-" + arch
            with tarfile.open(fileobj=io.BytesIO(blob(manifest["layers"][0])), mode="r:*") as layer:
                installed = [m for m in layer.getmembers() if m.isfile()]
                require(len(installed) == 1 and installed[0].name.removeprefix("./") ==
                        "app/node_modules/" + name + "/package.json", "wrong installed package path")
                require(installed[0].size < 4096, "unexpected fixture package size")
                package = json.load(layer.extractfile(installed[0]))
                require(package["name"] == name and package["version"] == "1.2.3", "wrong installed package")
            runnable[arch] = descriptor["digest"]
        require(set(runnable) == {"arm64", "amd64"} and set(attestations) == set(runnable.values()),
                "expected attestations for both runnable platforms")
        for arch, subject in runnable.items():
            statements = attestations[subject]
            sbom_digest, spdx = statements["https://spdx.dev/Document"]
            require(spdx["SPDXID"] == "SPDXRef-DOCUMENT" and spdx["spdxVersion"].startswith("SPDX-2."),
                    "expected an SPDX document")
            creators = spdx["creationInfo"]["creators"]
            syft = next((c for c in creators if c.lower().startswith("tool:") and "syft" in c.lower()), None)
            require(syft is not None, "document does not identify Syft")
            expected = "dockair-sbom-" + token + "-" + arch
            fixture_packages = [(p["name"], p.get("versionInfo")) for p in spdx["packages"]
                                if p.get("name", "").startswith("dockair-sbom-" + token + "-")]
            require(fixture_packages == [(expected, "1.2.3")], "incorrect SPDX package for " + arch)
            provenances = [value for kind, value in statements.items()
                           if kind.startswith("https://slsa.dev/provenance/")]
            require(len(provenances) == 1, "expected one provenance statement for " + arch)
            provenance_digest, provenance = provenances[0]
            definition = provenance.get("buildDefinition", provenance)
            require(definition["buildType"] in (
                "https://mobyproject.org/buildkit@v1",
                "https://github.com/moby/buildkit/blob/master/docs/attestations/slsa-definitions.md",
            ), "expected BuildKit provenance")
            build_config = definition.get("internalParameters", {}).get("buildConfig", provenance.get("buildConfig", {}))
            build_steps = len(build_config.get("llbDefinition", []))
            if max_provenance:
                require(build_steps > 0, "missing mode=max build definition for " + arch)
            reports[arch] = {"subject": subject, "sbom": sbom_digest, "provenance": provenance_digest,
                             "scanner": syft, "package": expected + "@1.2.3", "provenanceBuildSteps": build_steps}
    return {"index": digest, "platforms": reports}


if __name__ == "__main__":
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("archive")
    parser.add_argument("digest")
    parser.add_argument("token")
    parser.add_argument("--max-provenance", action="store_true")
    print(json.dumps(verify(**vars(parser.parse_args())), sort_keys=True))

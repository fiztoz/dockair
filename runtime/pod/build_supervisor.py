"""Build the opt-in pod supervisor against a private checkout of the pinned Apple SDK."""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

from verify import ENTITLEMENTS, PACKAGE, WORK


def call(command, **kwargs):
    subprocess.run(command, stdout=sys.stderr, check=True, **kwargs)


def output(command):
    return subprocess.check_output(command, text=True).strip()


def build_supervisor():
    # This scratch path belongs exclusively to the opt-in product. The stock module,
    # PodProbe and the system Apple Container installation use separate SDK sources.
    work = Path(os.environ.get("DOCKAIR_POD_BUILD_DIR", WORK / "supervisor")).resolve()
    work.mkdir(parents=True, exist_ok=True, mode=0o700)
    with (work / "build.lock").open("a+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        sources = sorted((PACKAGE / "Sources" / "PodSupervisor").rglob("*.swift"))
        if not sources:
            raise RuntimeError("PodSupervisor sources are missing")
        stdio = sorted(p for p in (PACKAGE / "Sources/PodStdio").rglob("*") if p.is_file())
        extensions = {"LinuxPod": PACKAGE / "RestartExitedMember.swift.inc",
                      "LinuxProcess": PACKAGE / "WaitForStreamExit.swift.inc"}
        recipe = hashlib.sha256()
        for path in [PACKAGE / "Package.resolved", PACKAGE / "Package.swift",
                     *extensions.values(), Path(__file__), *sources, *stdio]:
            recipe.update(path.name.encode() + b"\0" + path.read_bytes() + b"\0")
        recipe.update(output(["xcrun", "swift", "--version"]).encode())
        recipe.update(output(["xcrun", "--sdk", "macosx", "--show-sdk-path"]).encode())
        binary = work / ("PodSupervisor-" + recipe.hexdigest())
        if binary.is_file():
            call(["/usr/bin/codesign", "--verify", "--strict", binary])
            return binary

        scratch = work / "scratch"
        options = ["--package-path", PACKAGE, "--scratch-path", scratch, "--cache-path", WORK / "cache",
                   "--force-resolved-versions"]
        call(["xcrun", "swift", "package", *options, "resolve"])
        sdk = scratch / "checkouts/containerization"
        pin = next(p["state"] for p in json.loads((PACKAGE / "Package.resolved").read_bytes())["pins"]
                   if p["identity"] == "containerization")
        if pin["version"] != "0.54.0" or output(["git", "-C", sdk, "rev-parse", "HEAD"]) != pin["revision"]:
            raise RuntimeError("The pod restart extension requires the pinned Containerization 0.54.0 checkout")
        patches = {}
        for component, extension in extensions.items():
            relative = "Sources/Containerization/" + component + ".swift"
            source = sdk / relative
            original = subprocess.check_output(["git", "-C", sdk, "show", pin["revision"] + ":" + relative])
            expected = original + b"\n" + extension.read_bytes()
            patches[source] = expected
            # Replace the inode so a shared Git object or another checkout can never be modified.
            if source.read_bytes() != expected:
                with tempfile.NamedTemporaryFile(dir=source.parent, delete=False) as stream:
                    replacement = Path(stream.name)
                    stream.write(expected)
                try:
                    os.replace(replacement, source)
                finally:
                    replacement.unlink(missing_ok=True)

        build = ["xcrun", "swift", "build", *options, "--jobs", "4", "-Xswiftc", "-DDOCKAIR_POD_RESTART_API"]
        call([*build, "--product", "PodSupervisor"])
        if any(source.read_bytes() != expected for source, expected in patches.items()):
            raise RuntimeError("SwiftPM changed the SDK checkout during the supervisor build")
        products = Path(output([*build, "--show-bin-path"]))
        with tempfile.TemporaryDirectory(dir=work, prefix="sign-") as tmp:
            candidate = Path(tmp) / "PodSupervisor"
            shutil.copy2(products / "PodSupervisor", candidate)
            entitlements = Path(tmp) / "vz.entitlements"
            entitlements.write_bytes(plistlib.dumps(ENTITLEMENTS))
            call(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none",
                  "--entitlements", entitlements, candidate])
            call(["/usr/bin/codesign", "--verify", "--strict", candidate])
            actual = subprocess.check_output(["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", candidate],
                                             stderr=subprocess.DEVNULL)
            if plistlib.loads(actual) != ENTITLEMENTS:
                raise RuntimeError("Unexpected supervisor signing entitlements")
            os.replace(candidate, binary)
        return binary


if __name__ == "__main__":
    print(build_supervisor())

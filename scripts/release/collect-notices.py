#!/usr/bin/env python3
"""Collect license and notice files for the resolved binary dependencies."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
CHECKOUTS = ROOT / ".build" / "checkouts"
EXCLUDED = {".git", ".build", "test", "tests", "testing", "fixtures", "testdata", "examples", "benchmarks"}
NAME = re.compile(r"^(?:licen[cs]e|notices?|copying|patents)(?:[._-].*)?$", re.I)
IDENTITY = re.compile(r"^[a-z0-9][a-z0-9._-]*$")


def fail(message):
    raise RuntimeError(message)


def pins(path):
    return json.loads(path.read_text())["pins"]


def collect(output, with_pod):
    packages = pins(ROOT / "Package.resolved")
    by_identity = {p["identity"]: p for p in packages}
    for pin in pins(ROOT / "runtime/pod/Package.resolved"):
        main = by_identity.get(pin["identity"])
        if not main or main["state"].get("revision") != pin["state"].get("revision"):
            fail("Pod dependency differs from root resolution: " + pin["identity"])
    if not CHECKOUTS.is_dir():
        fail("Missing Swift checkouts; resolve package dependencies first")
    checkouts = {}
    for path in CHECKOUTS.iterdir():
        if path.is_dir():
            key = path.name.casefold()
            if key in checkouts:
                fail("Ambiguous checkout: " + path.name)
            checkouts[key] = path

    sources = []
    for pin in packages:
        identity = pin["identity"]
        if not IDENTITY.fullmatch(identity):
            fail("Invalid package identity: " + identity)
        checkout = checkouts.get(identity.casefold())
        if not checkout:
            fail("Missing checkout for " + identity)
        revision = subprocess.check_output(
            ["git", "-C", str(checkout), "rev-parse", "HEAD"], text=True
        ).strip()
        if revision != pin["state"].get("revision"):
            fail("Checkout revision does not match Package.resolved: " + identity)
        found = []
        for current, dirs, files in os.walk(checkout, followlinks=False):
            dirs[:] = sorted(d for d in dirs if d.casefold() not in EXCLUDED and not d.startswith("."))
            for name in sorted(files):
                source = Path(current) / name
                if NAME.fullmatch(name) and source.is_file() and not source.is_symlink():
                    found.append(source)
        if not any(p.parent == checkout and p.name.lower().startswith(("license", "licence", "copying")) for p in found):
            fail("Missing root license for " + identity)
        sources.append((pin, checkout, found))

    go_files = []
    if with_pod:
        go_root = Path(subprocess.check_output(["go", "env", "GOROOT"], text=True).strip())
        go_license = go_root / "LICENSE"
        if not go_license.is_file():
            go_license = go_root.parent / "LICENSE"  # Homebrew places it in the keg root.
        if not go_license.is_file():
            fail("Go toolchain LICENSE is required for the optional pod")
        go_files.append(go_license)
        if (go_root / "PATENTS").is_file():
            go_files.append(go_root / "PATENTS")
    output.mkdir(parents=True, exist_ok=True)
    shutil.copy2(ROOT / "LICENSE", output / "LICENSE")
    shutil.copy2(ROOT / "NOTICE", output / "NOTICE")
    for pin, checkout, found in sources:
        target = output / "third-party" / pin["identity"]
        target.mkdir(parents=True, exist_ok=True)
        (target / "SOURCE.txt").write_text(
            pin["location"] + "\n" + json.dumps(pin["state"], sort_keys=True) + "\n"
        )
        for source in found:
            dest = target / source.relative_to(checkout)
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source, dest)
    if with_pod:
        go_target = output / "third-party" / "go-standard-library"
        go_target.mkdir(parents=True, exist_ok=True)
        for source in go_files:
            shutil.copy2(source, go_target / source.name)
        (go_target / "SOURCE.txt").write_text(subprocess.check_output(["go", "version"], text=True))


def main():
    if len(sys.argv) not in (2, 3) or (len(sys.argv) == 3 and sys.argv[2] != "--with-pod"):
        print("Usage: collect-notices.py OUTPUT_DIRECTORY [--with-pod]", file=sys.stderr)
        return 2
    try:
        staged = os.environ.get('DOCKAIR_RELEASE_NOTICES')
        if staged:
            source = Path(staged)
            if source != ROOT / 'bin/licenses' or not (source / 'third-party/go-standard-library/LICENSE').is_file():
                fail('Invalid staged release notices')
            shutil.copytree(source, Path(sys.argv[1]), dirs_exist_ok=True)
        else:
            collect(Path(sys.argv[1]), len(sys.argv) == 3)
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.CalledProcessError) as exc:
        print("collect-notices: " + str(exc), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

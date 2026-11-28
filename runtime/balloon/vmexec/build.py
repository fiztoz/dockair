"""Build the opt-in vmexec using Apple's pinned sources and Static Linux SDK."""

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
CONTAINERIZATION = "baf212e5a8e432e539beee325050aa26443a154d"
DEPENDENCIES = ("swift-argument-parser", "swift-log", "swift-system")
APPLE_SOURCES = (
    "Sources/CShim", "Sources/ContainerizationError", "Sources/ContainerizationOS",
    "Sources/ContainerizationOCI/Bundle.swift", "Sources/ContainerizationOCI/Spec.swift",
    "Sources/ContainerizationOCI/Spec+Redaction.swift", "Sources/ContainerizationOCI/ImageConfig.swift",
    "Sources/ContainerizationOCI/LinuxSeccomp+Decode.swift",
    "vminitd/Sources/Cgroup", "vminitd/Sources/LCShim", "vminitd/Sources/vmexec",
)


def export_commit(repository, revision, destination, paths=()):
    """Read committed files from the object database, independent of the active checkout."""
    destination.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryFile() as archive:
        subprocess.run(["git", "-C", repository, "archive", revision, *paths], stdout=archive, check=True)
        archive.seek(0)
        subprocess.run(["tar", "-xf", "-", "-C", destination], stdin=archive, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkouts", type=Path, default=ROOT / ".build/checkouts")
    parser.add_argument("--swift", default="swift", help="Swift 6.3.0 host compiler driver")
    parser.add_argument("--swift-sdks-path", type=Path, help="Directory containing the Swift 6.3 static Linux SDK bundle")
    parser.add_argument("--output", type=Path, required=True, help="New path for the aarch64 Linux executable")
    args = parser.parse_args()
    output = args.output.resolve()
    if output.exists():
        parser.error(f"Output already exists: {output}")
    compiler = shutil.which(args.swift)
    if not compiler:
        parser.error(f"Swift compiler not found: {args.swift}")
    compiler = str(Path(compiler).absolute())
    output.parent.mkdir(parents=True, exist_ok=True)

    apple = args.checkouts.resolve() / "containerization"
    lock = subprocess.check_output(["git", "-C", apple, "show", f"{CONTAINERIZATION}:vminitd/Package.resolved"])
    revisions = {p["identity"]: p["state"]["revision"] for p in json.loads(lock)["pins"]}
    with tempfile.TemporaryDirectory(prefix="vmexec-", dir=output.parent) as scratch:
        stage = Path(scratch)
        export_commit(apple, CONTAINERIZATION, stage, APPLE_SOURCES)
        # The registry client normally imports this module for the OCI target.
        # Make Bundle's POSIXError.fromErrno dependency explicit in the staged copy.
        bundle = stage / "Sources/ContainerizationOCI/Bundle.swift"
        bundle.write_text("import ContainerizationOS\n" + bundle.read_text())
        shutil.copyfile(HERE / "Package.swift", stage / "Package.swift")
        for name in DEPENDENCIES:
            export_commit(apple.parent / name, revisions[name], stage / "dependencies" / name)
        command = [
            compiler, "build", "--package-path", str(stage),
            "--cache-path", str(stage / ".cache"), "--config-path", str(stage / ".config"),
            "--security-path", str(stage / ".security"),
            "--swift-sdk", "aarch64-swift-linux-musl", "-c", "release",
            "--product", "vmexec", "-Xlinker", "-s", "-j", "4",
        ]
        if args.swift_sdks_path:
            command.extend(["--swift-sdks-path", str(args.swift_sdks_path.resolve())])
        subprocess.run(command, check=True)
        bin_path = Path(subprocess.check_output([*command, "--show-bin-path"], text=True).strip())
        os.link(bin_path / "vmexec", output)
    print(output)


if __name__ == "__main__":
    main()

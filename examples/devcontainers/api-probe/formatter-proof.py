"""Read the installed workspace extension and its activation record inside the guest."""

import json
import os
from pathlib import Path
import pwd
import re
import sys

extension_id, version = sys.argv[1:]
server = Path(pwd.getpwuid(os.getuid()).pw_dir) / ".vscode-server"
extensions = server / "extensions"
matches = []
for manifest in extensions.glob(f"{extension_id}-{version}*/package.json"):
    package = json.loads(manifest.read_text())
    if f"{package['publisher']}.{package['name']}" == extension_id and package["version"] == version:
        matches.append(manifest)
        assert package["extensionKind"] == ["workspace"]
assert len(matches) == 1, f"Expected one remote install of {extension_id}@{version}"

pattern = re.compile(r"ExtensionService#_doActivateExtension\s+" + re.escape(extension_id) + r"(?:,|\s|$)")
for log in sorted((server / "data/logs").rglob("*exthost*.log"), reverse=True):
    for line in log.read_text(errors="replace").splitlines():
        if pattern.search(line):
            print(json.dumps({"platform": sys.platform, "package": str(matches[0]), "activationLog": str(log),
                              "id": extension_id, "version": version}))
            sys.exit(0)
raise SystemExit(f"The remote extension host did not record activation of {extension_id}")

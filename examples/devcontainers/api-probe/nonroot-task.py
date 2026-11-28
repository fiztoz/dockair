import hashlib
import json
import os
import pwd
import sys
from pathlib import Path

source = Path(__file__).resolve()
receipt = {
    "challenge": "__DOCKAIR_CHALLENGE__",
    "platform": sys.platform,
    "uid": os.geteuid(),
    "user": pwd.getpwuid(os.geteuid()).pw_name,
    "cwd": str(Path.cwd()),
    "source": str(source),
    "sha256": hashlib.sha256(source.read_bytes()).hexdigest(),
}
Path(sys.argv[1]).write_text(json.dumps(receipt) + "\n")

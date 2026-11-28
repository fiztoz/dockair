"""Forward a fixture ORAS invocation and record only whether its credential transport was correct."""
import json
from pathlib import Path
import subprocess
import sys

real, host, receipt = sys.argv[1:4]
args = sys.argv[4:]
if args == ["version"]:
    sys.exit(subprocess.call([real, *args]))
if "--registry-config" not in args or args[args.index("--registry-config") + 1] != "/dev/stdin":
    sys.exit("expected a request-scoped credential pipe")
if any(arg.split("=", 1)[0] in {"--password", "--identity-token", "--registry-token", "--token", "-p"} for arg in args):
    sys.exit("secret-bearing command option")
data = sys.stdin.buffer.read(65537)
if len(data) > 65536:
    sys.exit("fixture credential exceeded bound")
config = json.loads(data)
entry = config["auths"][host]
if set(config) != {"auths"} or set(config["auths"]) != {host} or set(entry) != {"registrytoken"}:
    sys.exit("unexpected credential scope or form")
if not entry["registrytoken"] or any(entry["registrytoken"] in arg for arg in args):
    sys.exit("credential on helper command line or empty credential")
with Path(receipt).open("a") as stream:
    stream.write(" ".join(args[:2]) + " stdin\n")
sys.exit(subprocess.run([real, *args], input=data).returncode)

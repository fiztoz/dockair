"""Verify Compose engine settings DockAir applies, accepts unchanged or refuses, on a stock gateway."""
import argparse
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "runtime/pod"))
from verification_gateway import require, run, serve

IMAGE = "alpine:3.22"
CAP_SYS_ADMIN = 1 << 21
WARNINGS = ("Log options max-size are not applied", "does not enforce no-new-privileges")


def verify(work, binary, client):
    plugins = work / "client/cli-plugins"
    plugins.mkdir(parents=True)
    plugin = shutil.which("docker-compose")
    require(plugin, "The Docker Compose plugin is required")
    (plugins / "docker-compose").symlink_to(Path(plugin).resolve(strict=True))
    env = {k: os.environ[k] for k in ("PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG") if k in os.environ}
    # The service uses no network, so the gateway needs no default-network anchor to outlive it.
    env.update(DOCKER_CONFIG=str(plugins.parent), DOCKER_HOST="unix://" + str(work / "docker.sock"),
               DOCKAIR_HOME=str(work / "state"), DOCKAIR_SOCKET=str(work / "docker.sock"),
               DOCKAIR_DEFAULT_NETWORK_ANCHOR="0")
    project = "fields-" + secrets.token_hex(5)
    model = work / "compose.json"
    # Applied settings, then values that restate what every DockAir container already has.
    service = {"image": IMAGE, "network_mode": "none", "pull_policy": "never", "command": ["sleep", "3600"],
               "stop_grace_period": "1s", "privileged": True,
               "logging": {"driver": "json-file", "options": {"max-size": "10m"}},
               "security_opt": ["no-new-privileges:true"], "cgroup": "private", "ipc": "private",
               "userns_mode": "host", "isolation": "default", "pids_limit": -1, "attach": False,
               "deploy": {"resources": {"reservations": {"cpus": "0.25"}}}}
    cli = [binary if client == "dockair" else "docker", "compose", "-p", project, "-f", model]
    name = project + "-app-1"

    def save(definition):
        model.write_text(json.dumps({"services": {"app": definition}}))

    def docker(*args):
        return run(["docker", *args], env).stdout.decode().strip()

    with serve(work, env, binary):
        require(docker("compose", "version", "--short").lstrip("v") == "5.8.0", "Expected Docker Compose 5.8.0")
        docker("image", "inspect", IMAGE)
        try:
            save(service)
            up = run([*cli, "up", "-d"], env)
            row, = json.loads(docker("inspect", name))
            require(row["State"]["Running"] and row["HostConfig"]["Privileged"] is True, "Privileged service not running")
            status = docker("exec", name, "cat", "/proc/self/status")
            effective = next(line.split()[1] for line in status.splitlines() if line.startswith("CapEff:"))
            require(int(effective, 16) & CAP_SYS_ADMIN, "Privileged guest lacks CAP_SYS_ADMIN: " + effective)
            warned = all(text in up.stderr.decode() for text in WARNINGS)
            if client == "dockair":
                require(warned, "DockAir Compose did not print the create warnings")
            save(dict(service, cpu_shares=512))
            refused = subprocess.run([*cli, "up", "-d"], env=env, capture_output=True, timeout=120)
            output = (refused.stdout + refused.stderr).decode(errors="replace")
            require(refused.returncode != 0 and "CPU shares" in output, "cpu_shares was not refused: " + output[-600:])
            kept, = json.loads(docker("inspect", name))
            if client == "dockair":
                require(kept["Id"] == row["Id"] and kept["State"]["Running"], "A refused definition disturbed the service")
        finally:
            save(service)
            run([*cli, "down"], env)
            family = ("com.dockair" if client == "dockair" else "com.docker") + ".compose.project="
            require(not docker("ps", "-aq", "--filter", "label=" + family + project), "Project containers remain")
    return {"client": client, "privileged_cap_sys_admin": True, "warnings_printed": warned,
            "cpu_shares_refused": True, "refused_definition_kept_service": client == "dockair" or None}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--client", required=True, choices=("docker", "dockair"))
    parser.add_argument("--dockair", type=Path, default=ROOT / "bin/dockair")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="da-fields-", dir="/private/tmp") as root:
        print(json.dumps(verify(Path(root), args.dockair.resolve(strict=True), args.client)))

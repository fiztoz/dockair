"""Compare Compose readiness deadlines using an isolated gateway and cached Alpine image."""
import argparse
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "runtime/pod"))
from verification_gateway import require, serve

SERVICE = """
    image: alpine:3.22
    pull_policy: never
    network_mode: none
    command: ["sleep", "infinity"]
    healthcheck:
      test: ["CMD", "test", "-e", "/tmp/ready"]
      start_period: 5m
      start_interval: 500ms
      interval: 1s
"""


def verify(work, binary, client):
    plugins = work / "docker-config/cli-plugins"
    plugins.mkdir(parents=True)
    (plugins / "docker-compose").symlink_to(Path(shutil.which("docker-compose")).resolve(strict=True))
    env = {key: os.environ[key] for key in ("PATH", "HOME", "USER", "TMPDIR", "LOGNAME", "LANG") if key in os.environ}
    env.update(DOCKER_CONFIG=str(plugins.parent), DOCKER_HOST="unix://" + str(work / "docker.sock"),
               DOCKAIR_HOME=str(work / "state"), DOCKAIR_SOCKET=str(work / "docker.sock"),
               DOCKAIR_DEFAULT_NETWORK_ANCHOR="0")

    def run(*args, status=True):
        result = subprocess.run(args, env=env, cwd=work, capture_output=True, text=True, timeout=100)
        if status:
            require(result.returncode == 0, result.stderr[-1200:])
        return result

    project = "timed-" + secrets.token_hex(5)
    model = work / "compose.yaml"
    compose = [str(binary) if client == "dockair" else "docker", "compose", "-p", project, "-f", str(model)]
    label_prefix = "com.dockair.compose." if client == "dockair" else "com.docker.compose."
    labels = ["--filter", "label=" + label_prefix + "project=" + project]

    def inventory():
        return [run("docker", *args, *labels).stdout.strip() for args in
                (["ps", "-aq"], ["network", "ls", "-q"], ["volume", "ls", "-q"])]

    def failure(args, message):
        start = time.monotonic()
        reply = run(*compose, *args, status=False)
        require(reply.returncode != 0 and message in reply.stderr, "Unexpected failure: " + reply.stderr[-1100:])
        return round(time.monotonic() - start, 3)

    def services():
        ids = run("docker", "ps", "-aq", *labels).stdout.split()
        return {r["Config"]["Labels"][label_prefix + "service"]: r
                for r in json.loads(run("docker", "inspect", *ids).stdout)} if ids else {}

    model.write_text("services:\n  first:" + SERVICE + "  second:" + SERVICE)
    with serve(work, env, binary):
        require(not any(inventory()), "Expected a fresh private project")
        run("docker", "image", "inspect", "alpine:3.22")
        try:
            failure(["up", "-d", "--wait-timeout=-1"], "non-negative")
            require(not any(inventory()), "Invalid timeout created project resources")
            up = failure(["up", "-d", "--wait", "--wait-timeout", "1"], "application not healthy after 1s")
            initial = services()
            require(set(initial) == {"first", "second"} and all(r["State"]["Running"] for r in initial.values()),
                    "Readiness failure did not leave both services running")
            run(*compose, "stop")
            start = failure(["start", "--wait", "--wait-timeout", "1"], "application not healthy after 1s")
            # Without --wait, the option alone leaves the running unready services in place.
            run(*compose, "up", "-d", "--wait-timeout", "1")
            for name, row in services().items():
                require(initial[name]["Id"] == row["Id"] and row["State"]["Health"]["Status"] == "starting",
                        "Start or repeat up changed the container or declared it ready")
                run("docker", "exec", row["Id"], "touch", "/tmp/ready")
            run(*compose, "start", "--wait", "--wait-timeout", "20")
            require(all(r["State"]["Health"]["Status"] == "healthy" for r in services().values()),
                    "A successful wait returned before healthy")
            run(*compose, "start", "--wait", "--wait-timeout=-1")
            run(*compose, "down", "--volumes")
            require(not any(inventory()), "Readiness project was not removed")

            (work / "watched.txt").touch()
            model.write_text("services:\n  db:" + SERVICE + "  app:" + SERVICE +
                             "    depends_on:\n      db:\n        condition: service_healthy\n" +
                             "    develop:\n      watch:\n        - action: restart\n          path: ./watched.txt\n")
            dependency = failure(["up", "-d", "--wait-timeout", "1"], "timeout waiting for dependencies")
            state = services()
            require(state["db"]["State"]["Running"] and not state.get("app", {}).get("State", {}).get("Running"),
                    "The dependent started before its required database was ready")
            failure(["up", "--watch", "--wait", "--wait-timeout", "1"], "--wait cannot be combined")
            watch = failure(["up", "--watch", "--wait-timeout", "1"], "timeout waiting for dependencies")
        finally:
            run(*compose, "down", "--volumes", "--remove-orphans")
            require(not any(inventory()), "Timeout checks retained project resources")
    return dict(client=client, up_seconds=up, start_seconds=start, dependency_seconds=dependency, watch_seconds=watch,
                negative_rejected=True, ids_retained=True, healthy=True, default_wait_not_implied=True,
                dependency_bounded=True, cleanup=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dockair", type=Path, default=ROOT / "bin/dockair")
    parser.add_argument("--client", choices=["docker", "dockair"], required=True)
    args = parser.parse_args()
    os.umask(0o077)
    work = Path(tempfile.mkdtemp(prefix="da-wait-", dir="/private/tmp"))
    try:
        print(json.dumps(verify(work, args.dockair.resolve(strict=True), args.client)))
    except BaseException:
        print("Private wait diagnostics retained in", work, file=sys.stderr)
        raise
    shutil.rmtree(work)

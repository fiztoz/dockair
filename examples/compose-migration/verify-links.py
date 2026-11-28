"""Verify legacy Compose links from the subscriber and an unlinked peer on stock Apple Container."""
import argparse
import json
import os
from pathlib import Path
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "runtime/pod"))
from verification_gateway import require, serve

IMAGE = "python:3.12-alpine"
DNS_PROBE = """
import json, socket, sys, time
expected = json.loads(sys.argv[1])
def resolve(name):
    try:
        return sorted({r[4][0] for r in socket.getaddrinfo(name, None, socket.AF_INET)})
    except socket.gaierror as err:
        if err.errno == socket.EAI_AGAIN:
            return None
        if err.errno not in (socket.EAI_NONAME, getattr(socket, "EAI_NODATA", socket.EAI_NONAME)):
            raise
        return []
deadline = time.monotonic() + 30
while True:
    result = {name: resolve(name) for name in expected}
    if result == expected: break
    if time.monotonic() >= deadline: raise RuntimeError(f'{result} != {expected}')
    time.sleep(0.3)
"""


def verify(work, binary, client):
    plugins = work / "client/cli-plugins"
    plugins.mkdir(parents=True)
    plugin = shutil.which("docker-compose")
    require(plugin, "The Docker Compose plugin is required")
    (plugins / "docker-compose").symlink_to(Path(plugin).resolve(strict=True))
    (plugins.parent / "config.json").write_text('{"auths":{"dockair.invalid":{}}}')
    project = "linkqual-" + secrets.token_hex(4)
    private_name = "private-" + secrets.token_hex(5)
    label = ("com.dockair" if client == "dockair" else "com.docker") + ".compose."
    selector = ["--filter", "label=" + label + "project=" + project]
    env = {k: os.environ[k] for k in ("HOME", "PATH", "LANG", "USER", "LOGNAME", "TMPDIR") if k in os.environ}
    env.update(DOCKER_CONFIG=str(plugins.parent), DOCKER_HOST="unix://" + str(work / "docker.sock"),
               DOCKAIR_HOME=str(work / "state"), DOCKAIR_SOCKET=str(work / "docker.sock"),
               DOCKAIR_DEFAULT_NETWORK_ANCHOR="0")
    model = work / "compose.json"
    services = {name: {"image": IMAGE, "pull_policy": "never", "command": ["sleep", "infinity"]}
                for name in ("provider", "subscriber", "observer")}
    services["subscriber"]["links"] = ["provider:" + private_name]
    model.write_text(json.dumps({"services": services}))

    def run(*args, timeout=120):
        result = subprocess.run(args, cwd=work, env=env, stdin=subprocess.DEVNULL, capture_output=True,
                                text=True, timeout=timeout)
        require(result.returncode == 0, f"{Path(args[0]).name} {args[1]}: {result.stderr[-1200:]}")
        return result.stdout.strip()

    def compose(*args):
        return run(binary if client == "dockair" else "docker", "compose", "-p", project, "-f", model,
                   *args, timeout=210)

    def project_rows():
        ids = run("docker", "ps", "-a", "-q", "--no-trunc", *selector).split()
        if not ids:
            return {}
        rows = json.loads(run("docker", "inspect", *ids))
        answer = {}
        for row in rows:
            name = row["Config"]["Labels"][label + "service"]
            require(row["Id"] in ids and name in services and name not in answer, "Unexpected project container")
            answer[name] = row
        return answer

    def check_dns(rows):
        network = project + "_default"
        provider = rows["provider"]
        address = provider["NetworkSettings"]["Networks"][network]["IPAddress"]
        require(address and all(r["State"]["Running"] for r in rows.values()), "Expected running network members")
        expected = provider["Name"].lstrip("/") + ":" + private_name
        subscriber = rows["subscriber"]
        require(expected in subscriber["HostConfig"]["Links"] and
                expected in subscriber["NetworkSettings"]["Networks"][network]["Links"],
                "Docker inspect lost the subscriber's link")
        for name, private_result in (("subscriber", [address]), ("observer", [])):
            run("docker", "exec", rows[name]["Id"], "python", "-c", DNS_PROBE,
                json.dumps({"provider": [address], private_name: private_result}))

    def require_empty_project():
        for args in (("ps", "-aq"), ("network", "ls", "-q"), ("volume", "ls", "-q")):
            require(not run("docker", *args, *selector), "Expected no project resources from docker " + " ".join(args))

    with serve(work, env, binary):
        require_empty_project()
        run("docker", "image", "inspect", "--format", "{{.Id}}", IMAGE)
        try:
            compose("up", "-d", "subscriber")
            require(set(project_rows()) == {"subscriber", "provider"}, "The link did not start its dependency")
            compose("up", "-d")
            first = project_rows()
            check_dns(first)
            observer = first["observer"]["Id"]
            # A replacement receives a new container ID and may receive a different address.
            services["provider"]["environment"] = {"REVISION": "two"}
            model.write_text(json.dumps({"services": services}))
            compose("up", "-d")
            second = project_rows()
            require(second["provider"]["Id"] != first["provider"]["Id"], "The provider was not replaced")
            require(second["observer"]["Id"] == observer, "The unrelated observer was replaced")
            check_dns(second)
        finally:
            original_error = sys.exc_info()[1]
            try:
                compose("down", "--volumes", "--remove-orphans")
                require_empty_project()
            except Exception as cleanup_error:
                if original_error is None:
                    raise
                print("Additional teardown failure:", cleanup_error, file=sys.stderr)
    return {"client": client, "implicit_dependency": True, "private_alias": True,
            "alias_after_provider_recreation": True, "observer_preserved": True, "cleanup": True}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--client", choices=("dockair", "docker"), required=True)
    parser.add_argument("--dockair", type=Path, default=ROOT / "bin/dockair")
    args = parser.parse_args()
    os.umask(0o077)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    work = Path(tempfile.mkdtemp(prefix="da-links-", dir="/private/tmp"))
    try:
        result = verify(work, args.dockair.resolve(strict=True), args.client)
    except BaseException:
        print("Private link verification diagnostics retained in", work, file=sys.stderr)
        raise
    shutil.rmtree(work)
    print(json.dumps(result))

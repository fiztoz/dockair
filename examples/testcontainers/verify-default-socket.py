"""Run four real clients with isolated settings and cached dependencies.

Usage: python3 examples/testcontainers/verify-default-socket.py /private/path/docker.sock
Default discovery requires the conventional socket alias to be installed separately.
With --explicit-host the positive control sets DOCKER_HOST to the private socket.
With --user-socket Java, Go and Node discover a DockAir user alias; Python
also exercises the documented one-time Docker CLI context selection.
"""

import argparse
from contextlib import contextmanager, nullcontext
import errno
import http.client
import json
import os
from pathlib import Path
import re
import shlex
import signal
import socket
import stat
import subprocess
import tempfile
import time
import uuid

ALIAS = Path("/var/run/docker.sock")
EXAMPLES = Path(__file__).resolve().parent.parent
LABEL = "test.dockair.default-socket"
IMAGES = {"java": "0.14.0", "go": "0.14.0", "python": "0.8.1", "node": "0.14.0"}


def api(path, route, method="GET", allow_missing=False):
    connection = http.client.HTTPConnection("localhost", timeout=20)
    try:
        connection.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        connection.sock.settimeout(20)
        connection.sock.connect(str(path))
        connection.request(method, route)
        response = connection.getresponse()
        data = response.read()
        if response.status == 404 and allow_missing:
            return None
        if not 200 <= response.status < 300:
            raise RuntimeError(f"{method} {route} returned {response.status}: {data[:500]!r}")
        return json.loads(data) if data else None
    finally:
        connection.close()


def verify_endpoint(path, mode):
    selected = path.lstat()
    if not path.is_absolute() or not stat.S_ISSOCK(selected.st_mode) or selected.st_uid != os.getuid():
        raise RuntimeError("supply the absolute path of the actual private socket owned by this user")
    endpoints = [path]
    # Ryuk can request the conventional socket inside its guest even when its
    # client used DOCKER_HOST. An existing alias must belong to this gateway.
    if mode == "user" and (os.path.lexists(ALIAS) or os.path.lexists(f"/run/user/{os.getuid()}/docker.sock")):
        raise RuntimeError("user-socket acceptance requires the system and UID runtime sockets to be absent")
    if mode == "system" or os.path.lexists(ALIAS):
        if not ALIAS.is_symlink():
            raise RuntimeError(f"expected a symlink at {ALIAS}")
        try:
            destination = ALIAS.stat()
        except OSError as error:
            raise RuntimeError(f"cannot stat the destination of {ALIAS}: {error}") from error
        # macOS firmlinks can present different resolved paths for one socket.
        # The kernel's device and inode identify the socket a client actually opens.
        if not os.path.samestat(destination, selected):
            raise RuntimeError(f"{ALIAS} points to device/inode {destination.st_dev}/{destination.st_ino}; "
                               f"selected {path} is {selected.st_dev}/{selected.st_ino}")
        endpoints.append(ALIAS)
    for endpoint in endpoints:
        info = api(endpoint, "/info")
        if (info.get("ID"), info.get("Name"), info.get("OperatingSystem")) != ("dockair", "dockair", "DockAir on macOS"):
            raise RuntimeError(f"{endpoint} did not identify itself as DockAir")
    return selected.st_dev, selected.st_ino


@contextmanager
def user_alias(home, path, env, language):
    binary = EXAMPLES.parent / "bin/dockair"
    installer_env = {**env, "CFFIXED_USER_HOME": str(home)}
    # The env command computes the default socket using the same Foundation
    # home as user-socket. Check it before permitting either filesystem change.
    computed = subprocess.check_output([binary, "env"], env=installer_env, text=True).strip()
    words = shlex.split(computed)
    prefix = "DOCKER_HOST=unix://"
    if len(words) != 2 or words[0] != "export" or not words[1].startswith(prefix):
        raise RuntimeError("could not read DockAir's isolated default socket")
    reported = Path(words[1][len(prefix):])
    # Foundation may standardize /private/tmp to /tmp on macOS.
    if (not reported.is_absolute() or reported.parts[-2:] != (".dockair", "docker.sock")
            or not reported.parent.parent.samefile(home)):
        raise RuntimeError("DockAir did not resolve the isolated home directory")
    alias = home / ".docker/run/docker.sock"
    receipt = alias.with_name(".dockair-user-socket")
    if os.path.lexists(alias) or os.path.lexists(receipt):
        raise RuntimeError("disposable profile already contains a socket or ownership receipt")
    def install(action):
        subprocess.run([binary, "user-socket", action, "--socket", path], env=installer_env, check=True, timeout=30)
    install("install")
    try:
        registered = receipt.lstat()
        if (not alias.is_symlink() or not receipt.is_symlink() or not os.path.samestat(alias.lstat(), registered)
                or registered.st_uid != os.getuid() or alias.resolve() != path.resolve() or not alias.samefile(path)):
            raise RuntimeError("DockAir user alias or ownership receipt mismatch")
        if api(alias, "/info").get("OperatingSystem") != "DockAir on macOS":
            raise RuntimeError("user alias did not reach DockAir")
        if language == "python":
            # Exercise both the pristine SDK transport selection and the documented
            # per-user Docker CLI context. The CLI has access only to this new HOME.
            project = EXAMPLES / "testcontainers-python"
            subprocess.run([project / ".venv/bin/python", "-I", project / "default_socket.py", "--pristine"],
                           env=env, cwd=project, check=True, timeout=30)
            def docker(*args):
                return subprocess.check_output(["docker", *args], env=env, cwd=home, text=True, timeout=30)
            docker("context", "create", "dockair-probe", "--description", "DockAir socket acceptance",
                   "--docker", f"host=unix://{alias}")
            docker("context", "use", "dockair-probe")
            current, = json.loads(docker("context", "inspect"))
            if current["Name"] != "dockair-probe" or current["Endpoints"]["docker"]["Host"] != f"unix://{alias}":
                raise RuntimeError("disposable Docker context has the wrong endpoint")
        yield
    finally:
        install("remove")
        if os.path.lexists(alias) or os.path.lexists(receipt):
            raise RuntimeError("DockAir did not release its user alias and receipt")


def inventory(path):
    return {
        "containers": sorted(c["Id"] for c in api(path, "/containers/json?all=1")),
        "networks": sorted(n["Id"] for n in api(path, "/networks")),
        "volumes": sorted(v["Name"] for v in api(path, "/volumes")["Volumes"] or []),
    }


def command(language, home):
    if language == "java":
        project = EXAMPLES / "testcontainers-java"
        m2 = Path(os.environ.get("MAVEN_USER_HOME", Path.home() / ".m2"))
        wrapper = (project / ".mvn/wrapper/maven-wrapper.properties").read_text()
        distribution = re.search(r"/(apache-maven-[\d.]+)-bin\.zip", wrapper).group(1)
        binaries = sorted((m2 / "wrapper/dists" / distribution).glob("*/bin/mvn"))
        if len(binaries) != 1:
            raise RuntimeError(f"expected one cached {distribution} wrapper under {m2}/wrapper/dists")
        settings = home / "settings.xml"
        settings.write_text("<settings/>")
        return project, [binaries[0], "-B", "-o", "-s", settings, "-gs", settings,
                         f"-Dmaven.repo.local={m2 / 'repository'}", "-Dtest=DefaultSocketAcceptance", "test"], {
            "MAVEN_SKIP_RC": "true", "JDK_JAVA_OPTIONS": f'"-Duser.home={home}"',
        }
    if language == "go":
        project = EXAMPLES / "testcontainers-go"
        modules, build = subprocess.check_output(["go", "env", "GOMODCACHE", "GOCACHE"], cwd=project,
                                                 text=True).splitlines()
        return project, ["go", "run", "-mod=readonly", "./cmd/defaultsocket"], {
            "GOENV": "off", "GOPROXY": "off", "GOSUMDB": "off", "GOTOOLCHAIN": "local",
            "GOMODCACHE": modules, "GOCACHE": build,
        }
    if language == "python":
        project = EXAMPLES / "testcontainers-python"
        return project, [project / ".venv/bin/python", "-I", project / "default_socket.py"], {}
    project = EXAMPLES / "testcontainers"
    return project, ["node", project / "default-socket.mjs"], {}


def session_pair(containers, marker, language):
    work = [c for c in containers if c["Labels"].get(LABEL) == marker]
    if not work:
        return None
    if len(work) != 1:
        raise RuntimeError("expected exactly one workload with this run's unique label")
    work = work[0]
    labels = work["Labels"]
    session = labels.get("org.testcontainers.session-id") or labels.get("org.testcontainers.sessionId")
    if not session:
        raise RuntimeError("workload missing its Testcontainers session label")
    name = "/reaper_" + session if language == "go" else "/testcontainers-ryuk-" + session
    matches = [c for c in containers if name in c["Names"] and
               re.search(r"(?:^|/)testcontainers/ryuk:" + re.escape(IMAGES[language]) + "$", c["Image"])]
    if len(matches) != 1 or matches[0]["State"] != "running" or work["State"] != "running":
        return None
    return work["Id"], matches[0]["Id"]


def wait_for_cleanup(path, baseline):
    deadline = time.monotonic() + 70
    while True:
        current = inventory(path)
        if current == baseline:
            return
        if time.monotonic() >= deadline:
            raise RuntimeError(f"inventory mismatch after cleanup; baseline={baseline}; current={current}")
        time.sleep(1)


def run_client(language, directory, path, identity, mode):
    if verify_endpoint(path, mode) != identity:
        raise RuntimeError("private gateway socket changed")
    baseline = inventory(path)
    home = directory / language
    home.mkdir(mode=0o700)
    env = {key: os.environ[key] for key in ("PATH", "JAVA_HOME", "LANG", "TMPDIR") if key in os.environ}
    env.update(HOME=str(home), XDG_CONFIG_HOME=str(home / ".config"), XDG_RUNTIME_DIR=str(home))
    if mode == "explicit":
        env["DOCKER_HOST"] = f"unix://{path}"
    # The clients use this value only for comparison after native discovery.
    # A healthy Docker-compatible backend alone does not prove which path was opened.
    expected = {"system": ALIAS, "explicit": path, "user": home / ".docker/run/docker.sock"}[mode]
    env["DOCKAIR_PROBE_EXPECT_SOCKET"] = str(expected)
    profile = user_alias(home, path, env, language) if mode == "user" else nullcontext()
    with profile:
        run_workload(language, home, path, identity, mode, env, baseline)


def run_workload(language, home, path, identity, mode, env, baseline):
    if verify_endpoint(path, mode) != identity:
        raise RuntimeError("gateway socket changed during profile setup")
    marker = f"dockair-{language}-{uuid.uuid4().hex}"
    receipt = home / "receipt"
    os.mkfifo(receipt, 0o600)
    cwd, argv, tools = command(language, home)
    env.update(tools, DOCKAIR_PROBE_MARKER=marker, DOCKAIR_PROBE_RECEIPT=str(receipt))
    label = {"explicit": "explicit DOCKER_HOST positive control", "system": "default socket discovery",
             "user": "user alias, Docker CLI context" if language == "python" else "user alias, default discovery"}[mode]
    log = home / "client.log"
    pair = None
    print(f"[{language} | {label}] starting", flush=True)
    with log.open("wb") as output:
        process = subprocess.Popen(argv, cwd=cwd, env=env, stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
    try:
        deadline = time.monotonic() + 300
        while process.poll() is None and time.monotonic() < deadline:
            # The client opens the FIFO only after it has checked its exact guest exec result.
            # A successful write proves both processes saw the same running workload and reaper.
            try:
                fd = os.open(receipt, os.O_WRONLY | os.O_NONBLOCK)
            except OSError as error:
                if error.errno != errno.ENXIO:
                    raise
                time.sleep(0.25)
                continue
            with os.fdopen(fd, "wb") as writer:
                pair = session_pair(api(path, "/containers/json?all=1"), marker, language)
                if pair is None or set(pair).intersection(baseline["containers"]):
                    raise RuntimeError("could not verify this workload and its running default Ryuk on the private gateway")
                writer.write(pair[0].encode("ascii"))
            break
        if pair is None or process.wait(timeout=60) != 0:
            raise RuntimeError("client failed to return the matching proof")
        lines = log.read_text().splitlines()
        selected = "DOCKAIR_SOCKET " + env["DOCKAIR_PROBE_EXPECT_SOCKET"]
        proof = f"DOCKAIR_PROOF {marker} {pair[0]}"
        if selected not in lines or proof not in lines or lines.index(selected) >= lines.index(proof):
            raise RuntimeError("client did not report its expected transport before its guest proof")
        finished = time.monotonic()
        wait_for_cleanup(path, baseline)
        print(f"[{language} | {label}] socket={env['DOCKAIR_PROBE_EXPECT_SOCKET']} {marker} "
              f"workload={pair[0]} ryuk={pair[1]} inventory restored "
              f"{time.monotonic() - finished:.1f}s after client exit", flush=True)
    except BaseException:
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()
        print(log.read_text(errors="replace")[-6000:], flush=True)
        # Prefer normal Ryuk cleanup even on a failed assertion. Recover only
        # confirmed run-owned IDs if the reaper itself fails or a client died early.
        try:
            wait_for_cleanup(path, baseline)
        except RuntimeError as cleanup_error:
            print(cleanup_error, flush=True)
            if verify_endpoint(path, mode) == identity:
                current = api(path, "/containers/json?all=1")
                owned = {c["Id"] for c in current if c["Labels"].get(LABEL) == marker}
                if pair:
                    owned.update(pair)
                for identifier in owned.difference(baseline["containers"]):
                    api(path, f"/containers/{identifier}?force=1", "DELETE", allow_missing=True)
                print("inventory after run-owned cleanup:", inventory(path), flush=True)
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("private_socket", type=Path)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--explicit-host", action="store_const", const="explicit", dest="mode",
                       help="positive control that selects the private socket through DOCKER_HOST")
    modes.add_argument("--user-socket", action="store_const", const="user", dest="mode",
                       help="use DockAir's per-user alias in fresh profiles with the system socket absent")
    parser.set_defaults(mode="system")
    args = parser.parse_args()
    path = args.private_socket
    identity = verify_endpoint(path, args.mode)
    for image in ["alpine:3.22", *sorted({f"testcontainers/ryuk:{tag}" for tag in IMAGES.values()})]:
        api(path, f"/images/{image}/json")
    if args.mode == "explicit":
        print(f"Explicit DOCKER_HOST positive control. Verified private DockAir socket {path}.", flush=True)
    elif args.mode == "user":
        print(f"User-socket acceptance. Verified private DockAir socket {path}; system socket absent.", flush=True)
    else:
        print(f"Default discovery. Verified {ALIAS} -> {path} and DockAir identity through both endpoints.", flush=True)
    with tempfile.TemporaryDirectory(prefix="dockair-socket-", dir="/private/tmp") as directory:
        for language in IMAGES:
            run_client(language, Path(directory), path, identity, args.mode)


if __name__ == "__main__":
    main()

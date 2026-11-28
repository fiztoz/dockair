"""Exercise Compose post_start and pre_stop hooks with a guest-written deployment log.

Based on Docker Compose v5.8.0's TestPostStartAndPreStopHook and failing-hook fixtures.
Both clients run against a private stock DockAir gateway with a cached Python image.
"""
import argparse
import errno
import fcntl
import json
import os
from pathlib import Path
import pty
import secrets
import select
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "runtime/pod"))
from verification_gateway import require, serve

IMAGE = "python:3.12-alpine"
RECORD = """
import json, os, sys
with open('/audit/deployment.jsonl', 'a') as audit:
    print(json.dumps([sys.argv[1], os.environ['ORIGIN'], os.geteuid(), os.getegid(),
                      os.getcwd(), os.environ['CONTEXT'], os.environ['DEPLOYMENT']]), file=audit)
"""

# A session leader stays alive in the command's original process group. Unlike an
# interactive shell, it never reclaims the terminal on behalf of the client.
CHECK_TERMINAL = """
import os, subprocess, sys, termios
group = os.getpgrp()
assert os.tcgetpgrp(0) == group
mode = termios.tcgetattr(0)
code = subprocess.call(sys.argv[1:])
assert os.tcgetpgrp(0) == group, 'terminal foreground group was not restored'
assert termios.tcgetattr(0) == mode, 'terminal mode was not restored'
print('terminal restored', flush=True)
sys.exit(code)
"""

TTY_GUEST = """
import json, os, pathlib, sys, time
assert all(os.isatty(fd) for fd in (0, 1, 2))
print('guest terminal ready', flush=True)
print('guest received ' + input(), flush=True)
deadline = time.monotonic() + 15
while time.monotonic() < deadline:
    records = pathlib.Path('/audit/deployment.jsonl').read_text().splitlines()
    if any(json.loads(line)[:2] == ['serve', 'terminal'] for line in records): break
    time.sleep(.05)
"""

PIPE_GUEST = """
import os, pathlib, sys, time
assert not any(os.isatty(fd) for fd in (0, 1, 2))
payload = sys.stdin.read().rstrip('\\n')
print('guest stdout ' + payload, flush=True)
print('guest stderr ' + payload, file=sys.stderr, flush=True)
marker = pathlib.Path('/tmp/failed-hook')
deadline = time.monotonic() + 15
while not marker.exists() or marker.read_text() != sys.argv[1]:
    if time.monotonic() >= deadline: sys.exit('failing hook did not run in the one-off')
    time.sleep(.05)
sys.exit(int(sys.argv[2]))
"""


def marker(event, override=False):
    hook = {"command": ["python", "-c", RECORD, event]}
    if override:
        hook.update(user="0:0", working_dir="/", environment={"CONTEXT": "hook override"})
    return hook


def failing_hook(code, diagnostic):
    script = ("import pathlib, sys; print('hook progress'); print(sys.argv[1], file=sys.stderr, flush=True); "
              "pathlib.Path('/tmp/failed-hook').write_text(sys.argv[1]); sys.exit(int(sys.argv[2]))")
    return {"command": ["python", "-c", script, diagnostic, str(code)]}


def terminal_run(args, work, env):
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))

    def own_terminal():
        os.setsid()
        fcntl.ioctl(0, termios.TIOCSCTTY, 0)

    try:
        with subprocess.Popen([sys.executable, "-c", CHECK_TERMINAL, *args], cwd=work, env=env,
                              stdin=slave, stdout=slave, stderr=slave, preexec_fn=own_terminal) as session:
            os.close(slave)
            slave = None
            transcript = bytearray()
            nonce = secrets.token_hex(10).encode()
            sent = False
            deadline = time.monotonic() + 90
            try:
                while True:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0 or not select.select([master], [], [], remaining)[0]:
                        raise TimeoutError(f"Terminal run timed out: {transcript[-2000:]!r}")
                    try:
                        chunk = os.read(master, 4096)
                    except OSError as error:
                        if error.errno != errno.EIO:
                            raise
                        chunk = b""
                    if not chunk:
                        break
                    transcript.extend(chunk)
                    require(len(transcript) < 65536, "Unexpectedly large terminal transcript")
                    if not sent and b"guest terminal ready" in transcript:
                        os.write(master, nonce + b"\n")
                        sent = True
                require(session.wait(timeout=5) == 0 and b"guest received " + nonce in transcript
                        and b"terminal restored" in transcript, f"Foreground terminal failed: {transcript[-2000:]!r}")
            except BaseException:
                # The attached Docker child may own a separate foreground group on this private PTY.
                groups = {session.pid}
                try:
                    foreground = os.tcgetpgrp(master)
                    if foreground > 0:
                        groups.add(foreground)
                except OSError:
                    pass
                for group in groups:
                    try:
                        os.killpg(group, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                session.wait(timeout=5)
                raise
    finally:
        os.close(master)
        if slave is not None:
            os.close(slave)


def verify(work, binary, client, foreground=None):
    plugins = work / "client/cli-plugins"
    plugins.mkdir(parents=True)
    plugin = shutil.which("docker-compose")
    require(plugin, "The Docker Compose plugin is required")
    (plugins / "docker-compose").symlink_to(Path(plugin).resolve(strict=True))
    (plugins.parent / "config.json").write_text('{"auths":{"dockair.invalid":{}}}')
    env = {k: os.environ[k] for k in ("HOME", "PATH", "USER", "LOGNAME", "TMPDIR", "LANG") if k in os.environ}
    env.update(DOCKER_CONFIG=str(plugins.parent), DOCKER_HOST="unix://" + str(work / "docker.sock"),
               DOCKAIR_HOME=str(work / "state"), DOCKAIR_SOCKET=str(work / "docker.sock"),
               DOCKAIR_DEFAULT_NETWORK_ANCHOR="0")
    project = "hooks-" + secrets.token_hex(5)
    token = secrets.token_hex(10)
    model = work / "compose.json"
    shared = work / "audit"
    shared.mkdir()
    shared.chmod(0o755)
    audit = shared / "deployment.jsonl"
    audit.touch()
    audit.chmod(0o666)  # Both hook UIDs append here. The host project directory is private.
    ordinary = project + "-api-1"
    oneoff = project + "-maintenance"
    cli = [binary if client == "dockair" else "docker", "compose", "-p", project, "-f", model]
    prefix = "com.dockair.compose." if client == "dockair" else "com.docker.compose."
    post = ("prepare", "serve")
    pre = ("drain", "flush")
    service = {"image": IMAGE, "pull_policy": "never", "network_mode": "none", "cpus": 1, "mem_limit": "256m",
               "user": "1000:1000", "working_dir": "/tmp", "command": ["sleep", "3600"], "stop_grace_period": "1s",
               "environment": {"CONTEXT": "service default", "ORIGIN": "service", "DEPLOYMENT": token},
               "volumes": [{"type": "bind", "source": str(shared), "target": "/audit"}],
               "post_start": [marker("prepare", override=True), marker("serve")],
               "pre_stop": [marker("drain"), marker("flush", override=True)]}
    expected = []

    def save():
        model.write_text(json.dumps({"services": {"api": service}}))

    def run(*args, failure=None, pipe=None):
        with subprocess.Popen(args, cwd=work, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, start_new_session=True, text=True) as process:
            try:
                stdout, stderr = process.communicate(input=pipe[0] + "\n" if pipe else None, timeout=120)
            except BaseException:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                process.wait(timeout=5)
                raise
        if pipe:
            payload = pipe[0]
            require(stdout == "guest stdout " + payload + "\n" and "guest stderr " + payload in stderr and
                    "guest stdout " + payload not in stderr, f"Foreground streams differ: {stdout!r}, {stderr!r}")
        if failure:
            code, diagnostic = failure
            output = stdout + stderr
            require(process.returncode != 0 and f"api hook exited with status {code}" in output and diagnostic in output,
                    f"Missing hook failure status or diagnostic: {output[-1800:]}")
        else:
            require(process.returncode == (pipe[1] if pipe else 0),
                    f"{Path(args[0]).name} {args[1]} exited {process.returncode}: {stderr[-1800:]}")
        return stdout.strip()

    def compose(*args, **kwargs):
        return run(*cli, *args, **kwargs)

    def container(name, running, one_off=False):
        row, = json.loads(run("docker", "inspect", name))
        labels = row["Config"]["Labels"]
        family = "com.docker.compose." if one_off else prefix
        require(labels.get(family + "project") == project and labels.get(family + "service") == "api" and
                row["State"]["Running"] == running, f"Unexpected project container state for {name}")
        if one_off:
            require(labels.get("com.docker.compose.oneoff") == "True", "Expected a Compose one-off")
        return row

    def ledger(*events, origin="service"):
        for event in events:
            identity = [0, 0, "/", "hook override"] if event in ("prepare", "flush") else [1000, 1000, "/tmp", "service default"]
            expected.append([event, origin, *identity, token])
        rows = [json.loads(line) for line in audit.read_text().splitlines()]
        require(rows == expected, f"Guest hook records differ at step {len(expected)}: {rows!r} != {expected!r}")

    def project_resources():
        inventory = {}
        for kind, listing in (("container", ["ps", "-aq", "--no-trunc"]), ("network", ["network", "ls", "-q"]),
                              ("volume", ["volume", "ls", "-q"])):
            ids = set()
            for family in {prefix, "com.docker.compose."}:
                ids.update(run("docker", *listing, "--filter", "label=" + family + "project=" + project).split())
            inventory[kind] = sorted(ids)
        return inventory

    def cleanup():
        # A failed pre_stop can intentionally block down. Suppress it only for teardown.
        service.pop("pre_stop", None)
        service.pop("post_start", None)
        save()
        try:
            compose("down", "--volumes", "--remove-orphans")
        finally:
            for kind, ids in project_resources().items():
                if ids:
                    remove = ["rm", "-fv"] if kind == "container" else [kind, "rm"]
                    run("docker", *remove, *ids)
            require(not any(project_resources().values()), "Lifecycle project resources survived cleanup")

    save()
    with serve(work, env, binary):
        version = run("docker", "compose", "version", "--short")
        require(version.lstrip("v").split("-")[0] == "5.8.0", f"Expected Docker Compose 5.8.0, found {version}")
        run("docker", "image", "inspect", IMAGE)
        require(not any(project_resources().values()), "Expected a fresh private project")
        try:
            compose("up", "-d")
            first = container(ordinary, True)
            ledger(*post)
            compose("up", "-d")
            require(container(ordinary, True)["Id"] == first["Id"], "An unchanged up replaced the service")
            ledger()

            compose("stop", "api")
            container(ordinary, False)
            ledger(*pre)
            compose("start", "api")
            started = container(ordinary, True)
            require(started["Id"] == first["Id"], "Start replaced the service")
            ledger(*post)
            compose("restart", "api")
            restarted = container(ordinary, True)
            require(restarted["Id"] == first["Id"] and restarted["State"]["StartedAt"] != started["State"]["StartedAt"],
                    "Restart did not restart the existing service")
            ledger(*pre, *post)

            compose("run", "-d", "--no-deps", "--name", oneoff, "-e", "ORIGIN=maintenance", "api")
            job = container(oneoff, True, one_off=True)
            ledger(*post, origin="maintenance")
            run("docker", "rm", "-fv", job["Id"])
            if foreground in ("all", "tty"):
                name = project + "-terminal"
                terminal_run([*cli, "run", "--no-deps", "--name", name, "-e", "ORIGIN=terminal",
                              "api", "python", "-c", TTY_GUEST], work, env)
                job = container(name, False, one_off=True)
                require(job["Config"]["Tty"] and job["State"]["ExitCode"] == 0, "Expected a successful guest PTY run")
                ledger(*post, origin="terminal")
                run("docker", "rm", "-fv", job["Id"])
            compose("down")
            ledger(*pre)
            require(not any(project_resources().values()), "Down left hook service resources")

            # A failing migration aborts later hooks. A failing drain leaves the service live.
            migrate_error, drain_error = "migration-" + secrets.token_hex(6), "drain-" + secrets.token_hex(6)
            service["post_start"] = [marker("migration begin"), failing_hook(37, migrate_error), marker("unexpected")]
            service["pre_stop"] = [marker("drain begin"), failing_hook(41, drain_error), marker("unexpected")]
            save()
            compose("up", "-d", failure=(37, migrate_error))
            failed = container(ordinary, True)
            ledger("migration begin")
            compose("down", failure=(41, drain_error))
            require(container(ordinary, True)["Id"] == failed["Id"], "A failed drain removed the running container")
            ledger("drain begin")
            service["pre_stop"] = [marker("drain recovered")]
            save()
            compose("down")
            ledger("drain recovered")
            require(not any(project_resources().values()), "Corrected pre_stop did not finish teardown")
            if foreground in ("all", "pipe"):
                for code in (0, 23):
                    name = project + f"-pipe-{code}"
                    payload = secrets.token_hex(10)
                    # This failing post_start writes its diagnostic into the guest before PID 1 exits.
                    # A successful guest exposes that failure. A failing guest supplies its own status.
                    compose("run", "-T", "--no-deps", "--name", name, "-e", "ORIGIN=pipe", "api",
                            "python", "-c", PIPE_GUEST, migrate_error, str(code), pipe=(payload, code),
                            failure=None if code else (37, migrate_error))
                    job = container(name, False, one_off=True)
                    require(job["State"]["ExitCode"] == code and not job["Config"]["Tty"], "Unexpected piped guest state")
                    ledger("migration begin", origin="pipe")
                    run("docker", "rm", "-fv", job["Id"])
        finally:
            original = sys.exc_info()[1]
            try:
                cleanup()
            except Exception as error:
                if original is None:
                    raise
                print("Additional teardown failure:", error, file=sys.stderr)
    return {"client": client, "compose_version": version, "guest_hook_records": len(expected),
            "unchanged_up": True, "ordered_stop_start_restart_down": True, "detached_run": True,
            "foreground_verified": foreground or "skipped",
            "post_start_failure": 37, "pre_stop_failure": 41, "corrected_down": True, "cleanup": True}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--client", choices=("dockair", "docker"), required=True)
    parser.add_argument("--dockair", type=Path, default=ROOT / "bin/dockair")
    parser.add_argument("--foreground", nargs="?", const="all", choices=("all", "tty", "pipe"),
                        help="Also exercise terminal or piped one-off hook runs (defaults to both)")
    args = parser.parse_args()
    os.umask(0o077)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    work = Path(tempfile.mkdtemp(prefix="da-hooks-", dir="/private/tmp"))
    try:
        result = verify(work, args.dockair.resolve(strict=True), args.client, args.foreground)
    except BaseException:
        print("Private Compose hook diagnostics retained in", work, file=sys.stderr)
        raise
    shutil.rmtree(work)
    print(json.dumps(result))

"""Verify persistent stdin and guest terminals for regular Compose services on stock Apple Container."""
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

IMAGE = "alpine:3.22"
PROBE = """
fds=
for fd in 0 1 2; do
    if test -t "$fd"; then fds="${fds}T"; else fds="${fds}-"; fi
done
sequence=0
while IFS= read -r input; do
    sequence=$((sequence + 1))
    printf '%s' "$input" > /tmp/last-input
    printf 'pid=%s fds=%s sequence=%s input=%s\\n' "$$" "$fds" "$sequence" "$input"
done
"""


def kill_client(process):
    # Docker CLI may have started the Compose plugin in this group.
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    process.wait(timeout=5)


def expect_reply(reader, name, sequence, nonce, timeout=30):
    expected = f"pid=1 fds={'TTT' if name == 'terminal' else '---'} sequence={sequence} input=".encode() + nonce
    transcript = bytearray()
    deadline = time.monotonic() + timeout
    while expected not in transcript:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([reader], [], [], remaining)[0]:
            raise TimeoutError(f"Compose attach to {name} did not return {expected!r}: {transcript[-1600:]!r}")
        try:
            part = os.read(reader, 4096)
        except OSError as error:
            if error.errno != errno.EIO:
                raise
            part = b""
        require(part, f"Compose attach to {name} closed: {transcript[-1600:]!r}")
        transcript.extend(part)
        require(len(transcript) < 65536, f"Unexpected attach output: {transcript[-1600:]!r}")


def attach(compose, work, env, name, sequence):
    """Require a fresh reply from PID 1 through the service-named Compose CLI."""
    tty = name == "terminal"
    args = [*compose, "attach", "--sig-proxy=false"]
    master = slave = None
    options = dict(cwd=work, env=env)
    if tty:
        args.extend(["--index", "2", "--detach-keys", "ctrl-x,ctrl-y"])
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))

        def own_terminal():
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)

        options.update(stdin=slave, stdout=slave, stderr=slave, preexec_fn=own_terminal)
    else:
        options.update(stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)

    nonce = secrets.token_hex(12).encode()
    try:
        with subprocess.Popen([*args, name], **options) as process:
            try:
                if tty:
                    os.close(slave)
                    slave = None
                reader = master if tty else process.stdout.fileno()
                writer = master if tty else process.stdin.fileno()
                os.write(writer, nonce + b"\n")
                expect_reply(reader, name, sequence, nonce)
                if tty:
                    os.write(writer, b"\x18\x19")
                    # Docker CLI versions differ in the status returned for a local detach.
                    require(process.wait(timeout=10) in (0, 1), "Compose terminal detach failed")
                else:
                    # A disconnected pipe client must leave the service's input open for the next client.
                    process.stdin.close()
                    kill_client(process)
            except BaseException:
                kill_client(process)
                raise
    finally:
        for descriptor in (master, slave):
            if descriptor is not None:
                os.close(descriptor)
    return nonce


def verify_read_only_attach(compose, work, env, sequence):
    args = [*compose, "attach", "--no-stdin", "--sig-proxy=false", "pipe"]
    with subprocess.Popen(args, cwd=work, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, start_new_session=True) as observer:
        try:
            # The startup handshake has no CLI output. Wait until both clients
            # receive the same live reply before trying to write through the observer.
            deadline = time.monotonic() + 30
            while True:
                sequence += 1
                nonce = attach(compose, work, env, "pipe", sequence)
                try:
                    expect_reply(observer.stdout.fileno(), "pipe", sequence, nonce, timeout=1)
                    break
                except TimeoutError:
                    if time.monotonic() >= deadline:
                        raise
            observer.stdin.write(b"read-only-" + secrets.token_hex(12).encode() + b"\n")
            observer.stdin.flush()
            nonce = attach(compose, work, env, "pipe", sequence + 1)
            expect_reply(observer.stdout.fileno(), "pipe", sequence + 1, nonce)
        finally:
            kill_client(observer)
    # A late write from the observer would also advance this final sequence.
    attach(compose, work, env, "pipe", sequence + 2)


def verify(work, binary, client):
    plugins = work / "client/cli-plugins"
    plugins.mkdir(parents=True)
    plugin = shutil.which("docker-compose")
    require(plugin, "The Docker Compose plugin is required")
    (plugins / "docker-compose").symlink_to(Path(plugin).resolve(strict=True))
    (plugins.parent / "config.json").write_text('{"auths":{"dockair.invalid":{}}}')
    socket_path = work / "docker.sock"
    env = {k: os.environ[k] for k in ("HOME", "PATH", "LANG", "USER", "LOGNAME", "TMPDIR") if k in os.environ}
    env.update(DOCKER_HOST="unix://" + str(socket_path), DOCKER_CONFIG=str(plugins.parent),
               DOCKAIR_SOCKET=str(socket_path), DOCKAIR_HOME=str(work / "state"), DOCKAIR_DEFAULT_NETWORK_ANCHOR="0")
    project = "interactive-" + secrets.token_hex(4)
    model = work / "compose.json"
    services = {name: {"image": IMAGE, "pull_policy": "never", "network_mode": "none", "cpus": 1, "mem_limit": "256m",
                       "command": ["sh", "-c", PROBE.replace("$", "$$")], "stop_grace_period": "1s",
                       "stdin_open": True, "tty": tty} for name, tty in (("terminal", True), ("pipe", False))}
    services["terminal"]["scale"] = 2
    model.write_text(json.dumps({"services": services}))
    compose = [binary if client == "dockair" else "docker", "compose", "-p", project, "-f", model]
    label = ("com.dockair" if client == "dockair" else "com.docker") + ".compose.project=" + project
    selector = ["--filter", "label=" + label]

    def run(*args, payload=None, timeout=120):
        with subprocess.Popen(args, cwd=work, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, start_new_session=True) as process:
            try:
                stdout, stderr = process.communicate(input=payload, timeout=timeout)
            except BaseException:
                kill_client(process)
                raise
            require(process.returncode == 0, f"{Path(args[0]).name} {args[1:]}: {stderr[-1400:]!r}")
            return stdout

    def assert_empty():
        for args in (("ps", "-aq"), ("network", "ls", "-q"), ("volume", "ls", "-q")):
            require(not run("docker", *args, *selector).strip(), f"Project resources remain after docker {args}")
        require(not run("docker", "ps", "-aq", "--filter", "label=com.docker.compose.project=" + project).strip(),
                "Project one-off container retained")

    def cleanup():
        errors = []
        try:
            run(*compose, "down", "--volumes", "--remove-orphans")
        except Exception as error:
            errors.append(str(error))
        # Down excludes one-offs and can fail partway. Reap any surviving VMs by
        # full ID and exact project label, keeping teardown errors visible.
        for project_label in dict.fromkeys((label, "com.docker.compose.project=" + project)):
            ids = run("docker", "ps", "-aq", "--no-trunc", "--filter", "label=" + project_label).decode().split()
            if ids:
                rows = json.loads(run("docker", "inspect", *ids))
                ordinary = [row["Id"] for row in rows if row["Config"]["Labels"].get("com.docker.compose.oneoff") != "True"]
                if ordinary:
                    errors.append(f"Compose down left regular containers: {ordinary}")
                run("docker", "rm", "-fv", *ids)
        assert_empty()
        require(not errors, "Compose teardown failed: " + "; ".join(errors))

    with serve(work, env, binary):
        run("docker", "image", "inspect", IMAGE)
        assert_empty()
        try:
            run(*compose, "up", "-d")
            for name, service in services.items():
                ids = run(*compose, "ps", "-q", name).decode().split()
                require(len(ids) == service.get("scale", 1), f"Unexpected replica count for {name}: {ids}")
                for row in json.loads(run("docker", "inspect", *ids)):
                    config = row["Config"]
                    require(row["State"]["Running"] and config["OpenStdin"] and config["Tty"] == service["tty"],
                            f"Incorrect service settings for {name}: {config.get('OpenStdin')}, {config.get('Tty')}")
                for sequence in (1, 2):
                    nonce = attach(compose, work, env, name, sequence)
                if name == "terminal":
                    require(run("docker", "exec", project + "-terminal-2", "cat", "/tmp/last-input") == nonce,
                            "The indexed attach did not reach terminal replica 2")
                    run("docker", "exec", project + "-terminal-1", "test", "!", "-e", "/tmp/last-input")
                else:
                    verify_read_only_attach(compose, work, env, sequence)

            # A foreground one-off from the TTY service explicitly requests a pipe.
            payload = b"compose run " + secrets.token_hex(12).encode() + b"\n"
            stdout = run(*compose, "run", "--rm", "--no-deps", "-T", "terminal", "sh", "-ec",
                         "! test -t 0 && ! test -t 1 && ! test -t 2 && cat", payload=payload)
            require(stdout == payload, f"One-off with -T returned {stdout!r}")
        finally:
            original = sys.exc_info()[1]
            try:
                cleanup()
            except Exception as cleanup_error:
                if original is None:
                    raise
                print("Additional teardown failure:", cleanup_error, file=sys.stderr)
    return {"client": client, "pid1_fds": {"terminal": "TTT", "pipe": "---"},
            "reattached": ["terminal", "pipe"], "terminal_replica": 2, "read_only_attach": True,
            "run_no_tty": True, "cleanup": True}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--client", choices=("dockair", "docker"), required=True)
    parser.add_argument("--dockair", type=Path, default=ROOT / "bin/dockair")
    args = parser.parse_args()
    os.umask(0o077)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    work = Path(tempfile.mkdtemp(prefix="da-interactive-", dir="/private/tmp"))
    try:
        result = verify(work, args.dockair.resolve(strict=True), args.client)
    except BaseException:
        print("Private interactive verification diagnostics retained in", work, file=sys.stderr)
        raise
    shutil.rmtree(work)
    print(json.dumps(result))

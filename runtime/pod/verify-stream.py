#!/usr/bin/env python3
"""Exercise Docker exec IO against a disposable pod using cached Python images."""
import json
import os
from pathlib import Path
import secrets
import select
import subprocess
import sys
import tempfile
import time

HOST = Path(__file__).with_name("host.py")


def check(value, error):
    if not value:
        raise RuntimeError(error)


def verify(work):
    project = "streamcheck-" + secrets.token_hex(8)
    state = work / project

    def cli(action, *arguments):
        return [sys.executable, HOST, action, "--state-dir", state, *arguments]

    spec = {"id": project, "cpus": 1, "memoryMiB": 512, "members": [
        {"name": service, "image": "python:3.12-alpine", "command": ["sleep", "infinity"]}
        for service in ("db", "app")]}
    try:
        started = subprocess.run(cli("up"), input=json.dumps(spec).encode(), stdout=subprocess.PIPE,
                                 check=True, timeout=600)
        generation = json.loads(started.stdout)["generation"]
        scope = ["--service", "app", "--generation", generation]

        def spawn(command, **opts):
            token = secrets.token_hex(12)
            request = work / (token + ".json")
            ready = work / (token + ".ready")
            request.write_text(json.dumps(dict(command=command, execID=token, **opts)))
            process = subprocess.Popen(cli("stream-exec", *scope, "--request-file", request, "--ready-file", ready),
                                       stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            deadline = time.monotonic() + 15
            while not ready.exists():
                if process.poll() is not None:
                    raise RuntimeError("Exec startup failed: " + process.stderr.read().decode(errors="replace"))
                if time.monotonic() > deadline:
                    process.kill()
                    process.wait()
                    raise RuntimeError("Exec never started")
                time.sleep(0.02)
            check(ready.read_bytes() == b"started\n", "Invalid readiness marker")
            return process, token

        blob = bytes(range(256)) * 8192
        process, _ = spawn(["python", "-c",
                            "import os,sys; actual=(os.getuid(),os.getcwd(),os.getenv('POD_TEST'),os.getenv('PYTHON_VERSION')); "
                            "assert actual==(65534,'/tmp','yes',None),actual; "
                            "data=sys.stdin.buffer.read(); sys.stdout.buffer.write(data); "
                            "sys.stderr.buffer.write(data[::-1]); sys.exit(39)"],
                           stdin=True, user="65534:65534", workingDir="/tmp", environment=["POD_TEST=yes", "PYTHON_VERSION"])
        out, err = process.communicate(blob, timeout=30)
        check((out, err, process.returncode) == (blob, blob[::-1], 39),
              f"Guest IO mismatch: stdout {len(out)}, stderr {len(err)}, exit {process.returncode}, "
              f"stderr suffix {err[-160:]!r}")

        process, _ = spawn(["python", "-c", "import sys; sys.stdout.buffer.write(bytes(range(256))*8192)"])
        time.sleep(4)
        out, err = process.communicate(timeout=30)
        check(process.returncode == 0 and out == blob and not err, "Slow reader lost guest output")

        cmd = ["python", "-u", "-c",
               "import os,sys; print('initial', *os.get_terminal_size()); "
               "sys.stdin.readline(); print('resized', *os.get_terminal_size())"]
        process, token = spawn(cmd, stdin=True, tty=True, rows=17, cols=53)
        check(select.select([process.stdout], [], [], 8)[0] and process.stdout.readline().strip() == b"initial 53 17",
              "Initial guest TTY size differed")
        subprocess.run(cli("resize-exec", *scope, "--exec-id", token, "--rows", "31", "--cols", "97"),
                       stdout=subprocess.PIPE, check=True, timeout=10)
        process.stdin.write(b"continue\n")
        process.stdin.flush()
        check(select.select([process.stdout], [], [], 8)[0], "Guest did not respond after resize")
        out = process.stdout.read()
        check(process.wait(timeout=10) == 0 and b"resized 97 31" in out and not process.stderr.read(),
              f"Guest TTY resize failed: {out!r}")
        process.stdin.close()

        process, _ = spawn(["/bin/sh", "-c", "echo $$; exec sleep 60"], stdin=True)
        check(select.select([process.stdout], [], [], 8)[0], "Missing process PID")
        pid = int(process.stdout.readline().strip())
        process.terminate()
        process.wait(timeout=8)
        deadline = time.monotonic() + 8
        while True:
            result = subprocess.run(cli("exec", "--service", "app", "--", "test", "!", "-d", f"/proc/{pid}"),
                                    capture_output=True, timeout=8)
            if result.returncode == 0:
                break
            check(time.monotonic() < deadline, "Disconnected guest exec process survived")
            time.sleep(0.1)
        print(json.dumps({"stdin_bytes": len(blob), "stdout_bytes": len(blob), "stderr_bytes": len(blob),
                          "guest_exit": 39, "slow_reader_seconds": 4, "pty_resize": True, "disconnect_kills_guest": True}))
    finally:
        if (state / "owner.json").is_file():
            subprocess.run(cli("down", "--volumes"), stdout=subprocess.PIPE, check=True, timeout=90)


if __name__ == "__main__":
    os.umask(0o077)
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="da-exec-test-") as folder:
        verify(Path(folder))

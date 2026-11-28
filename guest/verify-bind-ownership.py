#!/usr/bin/env python3
"""Exercise opt-in ownership-aware binds using two disposable stock VMs.

Requires a running Apple Container service, cached python:3.12-alpine, and
DOCKAIR_INIT_IMAGE naming a separately built init image. No images are built.
"""
import argparse
import json
import os
from pathlib import Path
import secrets
import shutil
import stat
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "runtime/pod"))
from verification_gateway import require, run, serve

IMAGE = "python:3.12-alpine"
LABEL = "dockair.verify.bind-ownership"


def metadata(path):
    info = path.stat()
    return (info.st_uid, info.st_gid, stat.S_IMODE(info.st_mode))


def eventually(check, description, timeout=30):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            if check():
                return
        except (FileNotFoundError, OSError, ValueError, RuntimeError):
            pass
        time.sleep(0.25)
    raise RuntimeError("Timed out waiting for " + description)


def verify(work, binary, init_image):
    require(init_image, "DOCKAIR_INIT_IMAGE must name the separately built init image")
    token = secrets.token_hex(12)
    source = work / "bind"
    source.mkdir(mode=0o777)
    source.chmod(0o777)
    existing = source / "existing"
    existing.write_text("host initial\n")
    existing.chmod(0o644)
    original = {p: metadata(p) for p in (source, existing)}
    config = work / "docker-config"
    config.mkdir()
    env = {k: os.environ[k] for k in ("PATH", "HOME", "USER", "LOGNAME", "LANG", "TMPDIR")
           if k in os.environ}
    env.update(DOCKER_CONFIG=str(config), DOCKAIR_HOME=str(work / "state"),
               DOCKER_HOST="unix://" + str(work / "docker.sock"), DOCKAIR_DEFAULT_NETWORK_ANCHOR="0",
               DOCKAIR_INIT_IMAGE=init_image)
    docker = lambda *args, **kw: run(["docker", *args], env, **kw)
    ids = []

    def guest(cid, code, *args):
        return docker("exec", cid, "python", "-c", code, *map(str, args), timeout=30).stdout.decode().strip()

    def guest_stat(cid, path):
        return json.loads(guest(cid, "import os,stat,json,sys; s=os.stat(sys.argv[1]); "
                               "print(json.dumps([s.st_uid,s.st_gid,stat.S_IMODE(s.st_mode)]))", path))

    def read(cid, path):
        return guest(cid, "import pathlib,sys; print(pathlib.Path(sys.argv[1]).read_text(), end='')", path)

    with serve(work, env, str(binary)):
        try:
            for index in range(2):
                cid = docker("run", "-d", "--pull", "never", "--network", "none",
                             "--name", f"bind-{token}-{index}",
                             "--label", LABEL + "=" + token,
                             "--label", LABEL + ".index=" + str(index),
                             "--mount", "type=bind,src=" + str(source) + ",dst=/rw",
                             "--mount", "type=bind,src=" + str(source) + ",dst=/ro,readonly",
                             IMAGE, "sleep", "infinity", timeout=240).stdout.decode().strip()
                require(cid and cid not in ids, "Container creation returned an invalid ID")
                ids.append(cid)
            rows = [json.loads(docker("inspect", cid).stdout)[0] for cid in ids]
            for index, (cid, row) in enumerate(zip(ids, rows)):
                labels = row["Config"].get("Labels") or {}
                require(row["Id"] == cid and row["State"]["Running"] and labels.get(LABEL) == token and
                        labels.get(LABEL + ".index") == str(index), "Container identity mismatch")
            first, second = ids
            boots = {read(cid, "/proc/sys/kernel/random/boot_id") for cid in ids}
            require(len(boots) == 2, "Expected separate VMs")
            # Guest metadata is virtual; changing it must not alter host metadata.
            guest(first, "import os; os.chown('/rw',1234,2345); os.chmod('/rw',0o750); "
                  "os.chown('/rw/existing',1234,2345); os.chmod('/rw/existing',0o600)")
            for cid in ids:
                eventually(lambda: guest_stat(cid, "/rw") == [1234, 2345, 0o750] and
                           guest_stat(cid, "/rw/existing") == [1234, 2345, 0o600],
                           "virtual ownership and mode")
            require(all(metadata(path) == value for path, value in original.items()),
                    "Pre-existing host ownership or mode changed")
            guest(first, "import os; os.setgid(2345); os.setuid(1234); "
                  "f=os.open('/rw/created', os.O_WRONLY|os.O_CREAT|os.O_EXCL, 0o600); "
                  "os.write(f,b'guest data\\n'); os.close(f)")
            require(guest_stat(first, "/rw/created") == [1234, 2345, 0o600], "New file ownership mismatch")
            eventually(lambda: (source / "created").read_text() == "guest data\n", "host guest-created file")
            eventually(lambda: read(second, "/rw/created") == "guest data" and
                       guest_stat(second, "/rw/created") == [1234, 2345, 0o600], "second VM guest-created file")
            guest(first, "import os; os.setgid(2345); os.setuid(1234); "
                  "open('/rw/created','w').write('guest edited\\n'); os.chmod('/rw/created',0o640)")
            eventually(lambda: (source / "created").read_text() == "guest edited\n", "host guest edit")
            eventually(lambda: read(second, "/rw/created") == "guest edited" and
                       guest_stat(second, "/rw/created") == [1234, 2345, 0o640], "second VM guest edit")
            guest(first, "import os; os.setgid(2345); os.setuid(1234); os.chmod('/rw/created',0o600)")
            guest(second, "import os; os.setgid(2345); os.setuid(12346); "
                  "\ntry: open('/rw/created','w')\nexcept PermissionError: pass\n"
                  "else: raise SystemExit('unauthorized write succeeded')")
            for cid in ids:
                eventually(lambda: read(cid, "/ro/created") == "guest edited", "read-only guest view")
            guest(first, "import errno\ntry: open('/ro/forbidden','w')\n"
                  "except OSError as exc: assert exc.errno in (errno.EROFS,errno.EACCES,errno.EPERM), exc\n"
                  "else: raise SystemExit('read-only write succeeded')")
            host_file = source / "from-host"
            host_file.write_text("host created\n")
            host_file.chmod(0o644)
            for cid in ids:
                eventually(lambda: read(cid, "/rw/from-host") == "host created", "guest host-created file")
            host_file.write_text("host edited\n")
            for cid in ids:
                eventually(lambda: read(cid, "/rw/from-host") == "host edited", "guest host-edited file")
            # These operations are optional on a host filesystem that does not support them.
            operations = json.loads(guest(first, """import errno,json,os
result = {}
for name, operation in [('hardlink', lambda: os.link('/rw/created','/rw/linked')),
                        ('rename', lambda: os.rename('/rw/created','/rw/renamed'))]:
    try:
        operation()
        result[name] = True
    except OSError as exc:
        if name != 'hardlink' or exc.errno not in (errno.ENOSYS, errno.EOPNOTSUPP, errno.EXDEV):
            raise
        result[name] = False
print(json.dumps(result))
"""))
            for name, filename in (("hardlink", "linked"), ("rename", "renamed")):
                if operations[name]:
                    eventually(lambda: (source / filename).read_text() == "guest edited\n" and
                               read(second, "/rw/" + filename) == "guest edited" and
                               guest_stat(second, "/rw/" + filename) == [1234, 2345, 0o600], name + " visibility")
            require(all(metadata(path) == value for path, value in original.items()),
                    "Pre-existing host ownership or mode changed")
        finally:
            selector = ["ps", "-aq", "--no-trunc", "--filter", "label=" + LABEL + "=" + token]
            # A failing docker run may already have created a container without returning its ID.
            owned = docker(*selector).stdout.decode().split()
            for cid in owned:
                row = json.loads(docker("inspect", cid).stdout)[0]
                labels = row["Config"].get("Labels") or {}
                index = labels.get(LABEL + ".index")
                require(row["Id"] == cid and labels.get(LABEL) == token and
                        index in ("0", "1") and row["Name"] == f"/bind-{token}-{index}",
                        "Refusing cleanup: container identity mismatch")
            for cid in owned:
                docker("rm", "-f", cid, timeout=240)
            require(not docker(*selector).stdout.strip(), "Test containers survived cleanup")
    return {"bind_ownership": True, "two_vms": True, "read_only": True,
            "unauthorized_write_rejected": True, "operations": operations, "cleanup": True}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dockair", required=True, type=Path, help="installed dockair executable")
    parser.add_argument("--init-image", default=os.environ.get("DOCKAIR_INIT_IMAGE"),
                        help="separately built init image (or DOCKAIR_INIT_IMAGE)")
    args = parser.parse_args()
    os.umask(0o077)
    work = Path(tempfile.mkdtemp(prefix="da-bo-", dir="/private/tmp"))
    try:
        result = verify(work, args.dockair.absolute(), args.init_image)
    except Exception as exc:
        print(json.dumps({"bind_ownership": False, "error": str(exc), "diagnostics": str(work)}), file=sys.stderr)
        return 1
    shutil.rmtree(work)
    print(json.dumps(result, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())

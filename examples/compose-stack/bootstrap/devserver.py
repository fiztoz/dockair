"""Development server: migrate and restart the app worker when synced files change.

This plays the role of a reloader such as
``nodemon -w src -w migrations -x 'migrate && serve'``. It owns a worker
process that serves HTTP and holds Linux inotify watches on the synced source
and migration directories. After a burst of changes settles it stops the
worker, applies pending migrations if a ``.sql`` file changed, and starts a new
worker. The container itself is not restarted, so its start time and this
process's boot token stay the same while the worker's pid and generation
change.

Migrations are applied here as well as at container start because Compose
Watch's initial sync copies files without restarting the service, even for a
``sync+restart`` rule (Compose 5.7.0); the first migrations arrive after boot.

Each watch is flat (not recursive): files live directly in the two
directories. The inotify calls go through ctypes because the Alpine base image
ships no bindings and this fixture installs nothing. A worker that exits on its
own is started again after a short pause, so an import error in edited code
does not stop the server.
"""

import ctypes
import ctypes.util
import errno
import json
import os
import select
import signal
import struct
import subprocess
import sys
import time
import uuid

APP_ROOT = os.environ.get("APP_ROOT", "/tmp/app")
HERE = os.path.dirname(os.path.abspath(__file__))
WORKER = os.path.join(HERE, "worker.py")
MIGRATE = os.path.join(HERE, "migrate.py")
# Watched directory -> the file suffix that counts as a change there.
WATCHED = {os.path.join(APP_ROOT, "src"): ".py", os.path.join(APP_ROOT, "migrations"): ".sql"}
BOOT_TOKEN = uuid.uuid4().hex
SETTLE_SECONDS = 0.3
RESPAWN_SECONDS = 1.0
STOP_SECONDS = 5.0
MIGRATE_SECONDS = 120

IN_NONBLOCK = 0o4000
IN_CLOEXEC = 0o2000000
IN_MODIFY = 0x00000002
IN_ATTRIB = 0x00000004
IN_CLOSE_WRITE = 0x00000008
IN_MOVED_FROM = 0x00000040
IN_MOVED_TO = 0x00000080
IN_CREATE = 0x00000100
IN_DELETE = 0x00000200
IN_DELETE_SELF = 0x00000400
IN_MOVE_SELF = 0x00000800
IN_IGNORED = 0x00008000
EVENT_MASK = (
    IN_MODIFY | IN_ATTRIB | IN_CLOSE_WRITE | IN_MOVED_FROM | IN_MOVED_TO | IN_CREATE | IN_DELETE
    | IN_DELETE_SELF | IN_MOVE_SELF
)
_EVENT = struct.Struct("iIII")


def log(**fields):
    print(json.dumps(fields, sort_keys=True), flush=True)


def _load_libc():
    """A libc handle exposing inotify; musl exports it from the loader."""
    candidates = [ctypes.util.find_library("c"), None, "libc.so.6"]
    for candidate in candidates:
        try:
            libc = ctypes.CDLL(candidate, use_errno=True)
        except OSError:
            continue
        if hasattr(libc, "inotify_init1") and hasattr(libc, "inotify_add_watch"):
            libc.inotify_init1.argtypes = [ctypes.c_int]
            libc.inotify_init1.restype = ctypes.c_int
            libc.inotify_add_watch.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_uint32]
            libc.inotify_add_watch.restype = ctypes.c_int
            return libc
    return None


class Watches:
    """One flat inotify watch per synced directory, sharing one descriptor."""

    def __init__(self):
        self.libc = _load_libc()
        self.fd = -1
        self.directories = {}  # watch descriptor -> directory
        if self.libc is not None:
            self.fd = self.libc.inotify_init1(IN_NONBLOCK | IN_CLOEXEC)
        for directory in WATCHED:
            self.arm(directory)

    @property
    def armed(self):
        return len(self.directories) == len(WATCHED)

    def arm(self, directory):
        if self.fd < 0:
            return
        os.makedirs(directory, exist_ok=True)
        descriptor = self.libc.inotify_add_watch(self.fd, directory.encode("utf-8"), EVENT_MASK)
        if descriptor >= 0:
            self.directories[descriptor] = directory

    def drain(self):
        """Read pending events; return the directories whose files changed."""
        changed = set()
        while True:
            try:
                data = os.read(self.fd, 64 * 1024)
            except OSError as error:
                if error.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
                    return changed
                raise
            offset = 0
            while offset + _EVENT.size <= len(data):
                descriptor, mask, _cookie, length = _EVENT.unpack_from(data, offset)
                offset += _EVENT.size
                name = data[offset : offset + length].split(b"\0", 1)[0].decode("utf-8", "replace")
                offset += length
                directory = self.directories.get(descriptor)
                if directory is None:
                    continue
                if mask & (IN_IGNORED | IN_DELETE_SELF | IN_MOVE_SELF):
                    # The directory itself was replaced: watch the new one and
                    # treat it as changed, since its whole content may differ.
                    del self.directories[descriptor]
                    self.arm(directory)
                    changed.add(directory)
                elif name.endswith(WATCHED[directory]) and not name.startswith("."):
                    changed.add(directory)


def migrate():
    """Run the migration script; a failure is logged and served anyway."""
    try:
        result = subprocess.run([sys.executable, MIGRATE], timeout=MIGRATE_SECONDS)
        status = "ok" if result.returncode == 0 else "failed"
    except subprocess.TimeoutExpired:
        status = "failed"
    log(event="migrate", status=status)
    return status


def start_worker(generation, reloader, migration):
    environment = dict(
        os.environ,
        BOOT_TOKEN=BOOT_TOKEN,
        WORKER_GENERATION=str(generation),
        RELOADER=reloader,
        MIGRATION_STATUS=migration,
    )
    worker = subprocess.Popen([sys.executable, WORKER], env=environment)
    log(event="worker-started", generation=generation, pid=worker.pid)
    return worker


def stop_worker(worker):
    if worker.poll() is not None:
        return
    worker.terminate()
    try:
        worker.wait(timeout=STOP_SECONDS)
    except subprocess.TimeoutExpired:
        worker.kill()
        worker.wait()


def main():
    wake_read, wake_write = os.pipe()
    os.set_blocking(wake_write, False)
    stopping = []

    def request_stop(signum, _frame):
        stopping.append(signum)
        try:
            os.write(wake_write, b"x")
        except BlockingIOError:
            pass

    signal.signal(signal.SIGTERM, request_stop)
    signal.signal(signal.SIGINT, request_stop)

    watches = Watches()

    def reloader():
        return "inotify" if watches.armed else "unavailable"

    log(event="boot", boot=BOOT_TOKEN, reloader=reloader(), watched=sorted(WATCHED))
    # The service command already ran the migration script before this process.
    migration = "ok"
    generation = 0
    worker = start_worker(generation, reloader(), migration)
    exited_at = None
    while not stopping:
        sources = [wake_read] + ([watches.fd] if watches.fd >= 0 else [])
        ready, _, _ = select.select(sources, [], [], 0.5)
        if stopping:
            break
        changed = watches.drain() if watches.fd in ready else set()
        if changed:
            # Let a burst of writes settle so a half-synced file is not loaded.
            while select.select([watches.fd], [], [], SETTLE_SECONDS)[0]:
                changed |= watches.drain()
            stop_worker(worker)
            if any(WATCHED[directory] == ".sql" for directory in changed):
                migration = migrate()
            generation += 1
            log(event="reload", generation=generation, changed=sorted(changed))
            worker = start_worker(generation, reloader(), migration)
            exited_at = None
        elif worker.poll() is not None:
            if exited_at is None:
                exited_at = time.monotonic()
                log(event="worker-exited", generation=generation, code=worker.returncode)
            elif time.monotonic() - exited_at >= RESPAWN_SECONDS:
                generation += 1
                worker = start_worker(generation, reloader(), migration)
                exited_at = None
    stop_worker(worker)
    log(event="stopped", boot=BOOT_TOKEN)


if __name__ == "__main__":
    main()

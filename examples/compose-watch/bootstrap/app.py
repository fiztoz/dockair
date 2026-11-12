#!/usr/bin/env python3
"""Compose Watch fixture: standard library only, no pip, no polling.

Content under ``WATCH_CONTENT_ROOT`` is read once at boot and re-read only
after the kernel reports Linux inotify events for the watched directory. HTTP
requests serve the cached snapshot, so a request never touches the filesystem.

The watch is deliberately *not* recursive: exactly one inotify watch is armed,
on ``WATCH_CONTENT_ROOT`` itself, and an event inside a nested directory is not
reported. Compose Watch still syncs nested paths; verifying that is done with
guest file reads, not with this counter. A framework that needs nested changes
has to arm a watch per directory itself.

``NESTED_DEMO_DIR`` is created at boot inside the watched root and is owned by
the container user, so the guest can write inside it and prove the single watch
stays flat.

``WATCH_CONFIG_PATH`` is read once at boot and never again. Configuration is
therefore only observable through the container restart performed by a Compose
Watch ``sync+restart`` rule, and a guest-side edit of the same file must not
change what the process reports.

The inotify system calls are reached through ctypes because the Alpine base
image ships no inotify bindings and this fixture installs nothing.
"""

import ctypes
import ctypes.util
import errno
import hashlib
import json
import os
import select
import struct
import sys
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CONTENT_ROOT = os.environ.get("WATCH_CONTENT_ROOT", "/tmp/app")
CONFIG_PATH = os.environ.get("WATCH_CONFIG_PATH", "/tmp/config/config.json")
NESTED_DEMO_DIR = os.path.join(CONTENT_ROOT, "nested-demo")
PORT = int(os.environ.get("WATCH_PORT", "8090"))
MAX_FILE_BYTES = 64 * 1024
BOOT_TOKEN = uuid.uuid4().hex

IN_MODIFY = 0x00000002
IN_ATTRIB = 0x00000004
IN_CLOSE_WRITE = 0x00000008
IN_MOVED_FROM = 0x00000040
IN_MOVED_TO = 0x00000080
IN_CREATE = 0x00000100
IN_DELETE = 0x00000200
IN_DELETE_SELF = 0x00000400
IN_MOVE_SELF = 0x00000800
IN_Q_OVERFLOW = 0x00004000
IN_IGNORED = 0x00008000
IN_ONLYDIR = 0x01000000
IN_NONBLOCK = 0o4000
IN_CLOEXEC = 0o2000000

EVENT_MASK = (
    IN_MODIFY
    | IN_ATTRIB
    | IN_CLOSE_WRITE
    | IN_MOVED_FROM
    | IN_MOVED_TO
    | IN_CREATE
    | IN_DELETE
    | IN_DELETE_SELF
    | IN_MOVE_SELF
    | IN_ONLYDIR
)

EVENT_NAMES = (
    (IN_CREATE, "CREATE"),
    (IN_DELETE, "DELETE"),
    (IN_MODIFY, "MODIFY"),
    (IN_CLOSE_WRITE, "CLOSE_WRITE"),
    (IN_MOVED_FROM, "MOVED_FROM"),
    (IN_MOVED_TO, "MOVED_TO"),
    (IN_ATTRIB, "ATTRIB"),
    (IN_DELETE_SELF, "DELETE_SELF"),
    (IN_MOVE_SELF, "MOVE_SELF"),
    (IN_IGNORED, "IGNORED"),
    (IN_Q_OVERFLOW, "Q_OVERFLOW"),
)

_EVENT = struct.Struct("iIII")
CACHE = None


def _load_libc():
    """Return a libc handle that exposes the inotify system calls.

    The Alpine base links musl, which exports libc symbols from the dynamic
    loader rather than a ``libc.so.6`` soname, so try the resolved library, the
    symbols already linked into this process, and finally the glibc soname.
    """
    candidates = []
    resolved = ctypes.util.find_library("c")
    if resolved:
        candidates.append(resolved)
    candidates.append(None)
    candidates.append("libc.so.6")
    for candidate in candidates:
        try:
            libc = ctypes.CDLL(candidate, use_errno=True)
        except OSError:
            continue
        if not (hasattr(libc, "inotify_init1") and hasattr(libc, "inotify_add_watch")):
            continue
        libc.inotify_init1.argtypes = [ctypes.c_int]
        libc.inotify_init1.restype = ctypes.c_int
        libc.inotify_add_watch.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_uint32]
        libc.inotify_add_watch.restype = ctypes.c_int
        return libc
    raise RuntimeError("this libc exposes neither inotify_init1 nor inotify_add_watch")


def read_content():
    """Return (content map, error) for the watched directory."""
    files = {}
    try:
        names = sorted(os.listdir(CONTENT_ROOT))
    except OSError as error:
        return {}, "listdir %s: %s" % (CONTENT_ROOT, error.strerror or error)
    for name in names:
        path = os.path.join(CONTENT_ROOT, name)
        try:
            info = os.lstat(path)
        except OSError:
            continue
        if not os.path.isfile(path) or os.path.islink(path):
            continue
        entry = {"bytes": info.st_size}
        if info.st_size <= MAX_FILE_BYTES:
            try:
                with open(path, "rb") as handle:
                    data = handle.read(MAX_FILE_BYTES + 1)
            except OSError as error:
                entry["error"] = error.strerror or str(error)
            else:
                entry["sha256"] = hashlib.sha256(data).hexdigest()
                entry["text"] = data.decode("utf-8", "replace")
        files[name] = entry
    return files, None


def read_config():
    """Read the configuration exactly once, at boot."""
    record = {"present": False, "loadedAt": "boot", "raw": None, "value": None}
    try:
        with open(CONFIG_PATH, "rb") as handle:
            raw = handle.read(MAX_FILE_BYTES + 1)
    except FileNotFoundError:
        return record
    except OSError as error:
        record["error"] = error.strerror or str(error)
        return record
    text = raw.decode("utf-8", "replace")
    record["present"] = True
    record["raw"] = text
    try:
        record["value"] = json.loads(text)
    except ValueError as error:
        record["error"] = "invalid JSON: %s" % error
    return record


class ContentCache:
    """Cached content snapshot, refreshed only from kernel inotify events."""

    def __init__(self, root, config):
        self.root = root
        self.config = config
        self.lock = threading.Lock()
        self.libc = None
        self.fd = None
        self.watch = -1
        self.inotify = False
        self.events = 0
        self.kinds = {}
        self.generation = 0
        self.files = {}
        self.error = None
        self.thread = None

    def start(self):
        try:
            self.libc = _load_libc()
        except (OSError, RuntimeError) as error:
            self.error = "libc inotify unavailable: %s" % error
        if self.libc is not None:
            fd = self.libc.inotify_init1(IN_NONBLOCK | IN_CLOEXEC)
            if fd < 0:
                self.error = "inotify_init1: %s" % os.strerror(ctypes.get_errno())
            else:
                self.fd = fd
                self._arm()
        files, error = read_content()
        self.files = files
        if error and not self.error:
            self.error = error
        self.generation = 1
        return self

    def _arm(self):
        """(Re)establish the directory watch; a replaced directory drops it."""
        if self.libc is None or self.fd is None:
            return False
        watch = self.libc.inotify_add_watch(self.fd, self.root.encode("utf-8"), EVENT_MASK)
        if watch < 0:
            self.inotify = False
            self.error = "inotify_add_watch %s: %s" % (self.root, os.strerror(ctypes.get_errno()))
            return False
        self.watch = watch
        self.inotify = True
        self.error = None
        return True

    def run(self):
        while True:
            if self.fd is None:
                return
            if self.watch < 0:
                # The watched directory was replaced or the watch was dropped.
                # Re-arm, then reload because the directory identity changed.
                if self._arm():
                    self._apply([], rescan=True)
                else:
                    time.sleep(0.05)
                    continue
            try:
                ready, _, _ = select.select([self.fd], [], [], 0.25)
            except (OSError, ValueError):
                return
            if not ready:
                continue
            try:
                data = os.read(self.fd, 65536)
            except OSError as error:
                if error.errno in (errno.EAGAIN, errno.EINTR):
                    continue
                self.error = "inotify read: %s" % (error.strerror or error)
                time.sleep(0.05)
                continue
            if not data:
                return
            self._apply(self._parse(data))

    @staticmethod
    def _parse(data):
        events = []
        offset = 0
        end = len(data)
        while offset + _EVENT.size <= end:
            watch, mask, _cookie, length = _EVENT.unpack_from(data, offset)
            offset += _EVENT.size
            name = data[offset : offset + length].split(b"\0", 1)[0].decode("utf-8", "replace")
            offset += length
            events.append((watch, mask, name))
        return events

    def _apply(self, events, rescan=False):
        if any(mask & (IN_IGNORED | IN_DELETE_SELF | IN_MOVE_SELF) for _, mask, _ in events):
            self.watch = -1
            rescan = True
        counted = [event for event in events if not event[1] & (IN_IGNORED | IN_Q_OVERFLOW)]
        if not counted and not rescan:
            return
        files, error = read_content()
        with self.lock:
            for _watch, mask, _name in counted:
                self.events += 1
                for bit, label in EVENT_NAMES:
                    if mask & bit:
                        self.kinds[label] = self.kinds.get(label, 0) + 1
            self.files = files
            if error:
                self.error = error
            self.generation += 1

    def snapshot(self):
        with self.lock:
            return {
                "boot": BOOT_TOKEN,
                "pid": os.getpid(),
                "inotify": self.inotify,
                "recursive": False,
                "watchRoot": self.root,
                "events": self.events,
                "eventKinds": dict(sorted(self.kinds.items())),
                "generation": self.generation,
                "content": {name: dict(entry) for name, entry in self.files.items()},
                "contentError": self.error,
                "config": dict(self.config),
            }


class Handler(BaseHTTPRequestHandler):
    server_version = "compose-watch-fixture"

    def do_GET(self):
        if self.path == "/health":
            self.respond({"ready": True, "boot": BOOT_TOKEN, "inotify": CACHE.inotify})
        elif self.path == "/":
            self.respond(CACHE.snapshot())
        else:
            self.send_error(404)

    def respond(self, body):
        encoded = json.dumps(body, sort_keys=True).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(encoded)))
        self.end_headers()
        self.wfile.write(encoded)

    def log_message(self, fmt, *args):
        sys.stderr.write("http %s\n" % (fmt % args))


def main():
    global CACHE
    os.makedirs(CONTENT_ROOT, exist_ok=True)
    # Created before the watch is armed, so arming does not report it.
    os.makedirs(NESTED_DEMO_DIR, exist_ok=True)
    config = read_config()
    CACHE = ContentCache(CONTENT_ROOT, config).start()
    CACHE.thread = threading.Thread(target=CACHE.run, name="inotify", daemon=True)
    CACHE.thread.start()
    print(
        json.dumps(
            {
                "boot": BOOT_TOKEN,
                "inotify": CACHE.inotify,
                "contentRoot": CONTENT_ROOT,
                "configPresent": config["present"],
            },
            sort_keys=True,
        ),
        flush=True,
    )
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    server.daemon_threads = True
    server.serve_forever()


if __name__ == "__main__":
    main()
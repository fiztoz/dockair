"""Transfer standard IO handles to a running supervisor and wait for its real guest exit."""
import array
import json
import os
import signal
import socket
import stat
import tempfile


def frame_bytes(size):
    parts = bytearray()
    while len(parts) < size:
        chunk = os.read(0, size - len(parts))
        if not chunk:
            raise ValueError("Incomplete exec metadata on stdin")
        parts.extend(chunk)
    return bytes(parts)


def private_parent(path):
    info = path.parent.lstat()
    if not (path.is_absolute() and stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid()
            and info.st_mode & 0o077 == 0):
        raise ValueError("Exec metadata requires a user-owned private directory")


def publish_ready(path):
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".started-") as temp:
        temp.write(b"started\n")
        temp.flush()
        os.link(temp.name, path)


def reply(reader):
    raw = reader.readline(64 * 1024 + 1)
    if len(raw) > 64 * 1024 or not raw.endswith(b"\n"):
        raise ValueError("Incomplete reply from pod supervisor")
    value = json.loads(raw)
    if not value.get("ok"):
        raise ValueError(value.get("error") or "Pod exec failed")
    return value


def execute(control, args, load):
    if args.request_file is not None:
        private_parent(args.request_file)
        spec = load(args.request_file)
    else:
        size = int.from_bytes(frame_bytes(4), "big")
        if not 0 < size <= 64 * 1024:
            raise ValueError("Invalid pod exec metadata size")
        spec = json.loads(frame_bytes(size))
    if args.ready_file:
        private_parent(args.ready_file)
        if os.path.lexists(args.ready_file):
            raise ValueError("Exec readiness file already exists")
    if not isinstance(spec, dict):
        raise ValueError("Expected a JSON exec request")
    spec.update(op="stream-exec", member=args.service, expectedIncarnation=args.generation)
    header = json.dumps(spec, separators=(",", ":")).encode() + b"\n"
    if len(header) > 64 * 1024:
        raise ValueError("Pod exec metadata exceeds size limit")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as channel:
        channel.settimeout(30)
        channel.connect(str(control))
        channel.sendall(header)
        with channel.makefile("rb") as reader:
            # This acknowledgment also ensures no buffered JSON read can consume
            # the marker byte carrying the three SCM_RIGHTS descriptors.
            reply(reader)
            rights = (socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [0, 1, 2]))
            if spec.get("expectedRunID"):
                # EOF on the request half asks the supervisor to kill this specific probe.
                # Keep reading until it acknowledges guest process and stream cleanup.
                signal.signal(signal.SIGTERM, lambda *_: channel.shutdown(socket.SHUT_WR))
            if channel.sendmsg([b"F"], [rights]) != 1:
                raise OSError("Failed to transfer exec descriptors")
            channel.settimeout(None)
            if reply(reader).get("started") is not True:
                raise ValueError("Missing pod exec start acknowledgement")
            if args.ready_file:
                publish_ready(args.ready_file)
            code = reply(reader).get("exitCode")
            if not isinstance(code, int) or not 0 <= code <= 255:
                raise ValueError("Invalid guest exit status")
            return code

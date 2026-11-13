"""Offline checks for examples/compose-stack/bootstrap: no network, no Docker.

Run as ``python3 -I compose-stack-clients.py <bootstrap directory>``. Every peer
is a scripted fake on one end of a socket pair, served by a thread in this
process. Prints ``compose-stack-clients-ok`` when every check passed.
"""

import base64
import hashlib
import hmac
import io
import os
import socket
import struct
import sys
import tempfile
import threading
from contextlib import redirect_stdout

sys.path.insert(0, sys.argv[1])
APP_ROOT = tempfile.mkdtemp(prefix="dockair-stack-clients-")
os.environ["APP_ROOT"] = APP_ROOT

import devserver  # noqa: E402
import migrate  # noqa: E402
import stackdb  # noqa: E402

PASSWORD = "local-dev"


class Peer:
    """Blocking helpers for the fake server end of a socket pair."""

    def __init__(self, sock):
        self.sock = sock
        self.reader = sock.makefile("rb")

    def exact(self, size):
        data = self.reader.read(size)
        assert data is not None and len(data) == size, "client closed early"
        return data

    def message(self):
        kind = self.exact(1)
        (length,) = struct.unpack("!i", self.exact(4))
        return kind, self.exact(length - 4)

    def send(self, kind, payload=b""):
        self.sock.sendall(kind + struct.pack("!i", len(payload) + 4) + payload)


def serve(target, sock, failures):
    def run():
        try:
            target(Peer(sock))
        except BaseException as error:  # reported by the main thread
            failures.append(error)
        finally:
            sock.close()

    thread = threading.Thread(target=run, daemon=True)
    thread.start()
    return thread


def check_scram_vector():
    first, bare = stackdb.scram_client_first("rOprNGfwEbeRWgbNEkqO", "user")
    assert first == "n,,n=user,r=rOprNGfwEbeRWgbNEkqO", first
    server_first = "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096"
    final, signature = stackdb.scram_client_final("pencil", bare, server_first, "rOprNGfwEbeRWgbNEkqO")
    assert final == (
        "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,"
        "p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ="
    ), final
    assert signature == "6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=", signature
    for hostile in (
        "r=someone-else,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096",
        "r=rOprNGfwEbeRWgbNEkqOx,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=0",
        "r=rOprNGfwEbeRWgbNEkqOx,i=4096",
    ):
        try:
            stackdb.scram_client_final("pencil", bare, hostile, "rOprNGfwEbeRWgbNEkqO")
        except stackdb.ProtocolError:
            continue
        raise AssertionError("a hostile server-first message was accepted")


def scram_server(peer, tamper=False):
    """Authenticate one startup with SCRAM-SHA-256 and verify the proof."""
    (length,) = struct.unpack("!i", peer.exact(4))
    startup = peer.exact(length - 4)
    assert struct.unpack("!i", startup[:4])[0] == stackdb.PROTOCOL_VERSION
    fields = startup[4:].split(b"\0")
    params = dict(zip(fields[0::2], fields[1::2]))
    assert params[b"user"] == b"dockair" and params[b"database"] == b"development", params
    peer.send(b"R", struct.pack("!i", 10) + b"SCRAM-SHA-256\0\0")
    kind, body = peer.message()
    assert kind == b"p"
    mechanism, _, rest = body.partition(b"\0")
    assert mechanism == b"SCRAM-SHA-256"
    (size,) = struct.unpack("!i", rest[:4])
    client_first = rest[4 : 4 + size].decode()
    assert client_first.startswith("n,,n=,r="), client_first
    bare = client_first[3:]
    nonce = bare.split("r=", 1)[1] + "server-part"
    salt = os.urandom(16)
    server_first = "r=%s,s=%s,i=4096" % (nonce, base64.b64encode(salt).decode())
    peer.send(b"R", struct.pack("!i", 11) + server_first.encode())
    kind, body = peer.message()
    assert kind == b"p"
    client_final = body.decode()
    without_proof, _, proof = client_final.rpartition(",p=")
    assert without_proof == "c=biws,r=" + nonce, without_proof
    salted = hashlib.pbkdf2_hmac("sha256", PASSWORD.encode(), salt, 4096)
    client_key = hmac.new(salted, b"Client Key", "sha256").digest()
    stored_key = hashlib.sha256(client_key).digest()
    auth_message = ",".join((bare, server_first, without_proof)).encode()
    signature = hmac.new(stored_key, auth_message, "sha256").digest()
    recovered = bytes(a ^ b for a, b in zip(base64.b64decode(proof), signature))
    assert hashlib.sha256(recovered).digest() == stored_key, "the client proof did not verify"
    server_key = hmac.new(salted, b"Server Key", "sha256").digest()
    verifier = hmac.new(server_key, auth_message, "sha256").digest()
    if tamper:
        verifier = bytes(len(verifier))
    peer.send(b"R", struct.pack("!i", 12) + b"v=" + base64.b64encode(verifier))
    if tamper:
        return
    peer.send(b"R", struct.pack("!i", 0))
    peer.send(b"S", b"server_version\x0017.6\x00")
    peer.send(b"K", struct.pack("!ii", 1, 2))
    peer.send(b"Z", b"I")


def extended(peer):
    """Read one Parse/Bind/Describe/Execute/Sync batch; return (sql, params)."""
    kind, body = peer.message()
    assert kind == b"P" and body[:1] == b"\0", kind
    sql = body[1:].split(b"\0", 1)[0].decode()
    kind, body = peer.message()
    assert kind == b"B" and body[:2] == b"\0\0", kind
    formats, count = struct.unpack("!hh", body[2:6])
    assert formats == 0
    offset = 6
    params = []
    for _ in range(count):
        (size,) = struct.unpack("!i", body[offset : offset + 4])
        offset += 4
        if size < 0:
            params.append(None)
        else:
            params.append(body[offset : offset + size].decode())
            offset += size
    assert body[offset:] == struct.pack("!h", 0), "results must be requested as text"
    for expected in (b"D", b"E", b"S"):
        kind, _ = peer.message()
        assert kind == expected, (kind, expected)
    return sql, params


def data_row(*values):
    payload = struct.pack("!h", len(values))
    for value in values:
        if value is None:
            payload += struct.pack("!i", -1)
        else:
            encoded = value.encode()
            payload += struct.pack("!i", len(encoded)) + encoded
    return payload


def postgres_session(peer):
    scram_server(peer)
    sql, params = extended(peer)
    assert sql == "SELECT id, body FROM notes WHERE body = $1 OR tag = $2", sql
    assert params == ["it's é", None], params
    peer.send(b"1")
    peer.send(b"2")
    peer.send(b"T", struct.pack("!h", 2))
    peer.send(b"D", data_row("1", "first"))
    peer.send(b"D", data_row("2", None))
    peer.send(b"C", b"SELECT 2\0")
    peer.send(b"Z", b"I")
    sql, params = extended(peer)
    assert sql == "SELECT count(*) FROM missing" and params == []
    peer.send(b"1")
    peer.send(b"E", b"SERROR\0C42P01\0Mrelation \"missing\" does not exist\0\0")
    peer.send(b"Z", b"I")
    kind, body = peer.message()
    assert kind == b"Q" and body == b"BEGIN; SELECT 1; COMMIT;\0", body
    peer.send(b"C", b"BEGIN\0")
    peer.send(b"T", struct.pack("!h", 1))
    peer.send(b"D", data_row("1"))
    peer.send(b"C", b"SELECT 1\0")
    peer.send(b"C", b"COMMIT\0")
    peer.send(b"Z", b"I")
    kind, _ = peer.message()
    assert kind == b"X", kind


def check_postgres():
    failures = []
    client, server = socket.socketpair()
    thread = serve(postgres_session, server, failures)
    with stackdb.Postgres(client, "dockair", "development", PASSWORD) as db:
        rows = db.execute("SELECT id, body FROM notes WHERE body = $1 OR tag = $2", ["it's é", None])
        assert rows == [("1", "first"), ("2", None)], rows
        try:
            db.execute("SELECT count(*) FROM missing")
        except stackdb.PostgresError as error:
            assert error.sqlstate == "42P01", error.sqlstate
        else:
            raise AssertionError("an ErrorResponse must raise PostgresError")
        assert db.script("BEGIN; SELECT 1; COMMIT;") == [("1",)], "the connection must stay usable after an error"
    thread.join(10)
    assert not failures, failures

    failures = []
    client, server = socket.socketpair()
    thread = serve(lambda peer: scram_server(peer, tamper=True), server, failures)
    try:
        stackdb.Postgres(client, "dockair", "development", PASSWORD)
    except stackdb.ProtocolError:
        pass
    else:
        raise AssertionError("a wrong SCRAM server signature must be refused")
    finally:
        client.close()
    thread.join(10)
    assert not failures, failures


def redis_session(peer):
    replies = [b"+PONG\r\n", b":5\r\n", b"$-1\r\n", b"$5\r\nhe\r\no\r\n", b"*2\r\n$1\r\na\r\n:1\r\n", b"-ERR boom\r\n"]
    expected = [
        [b"PING"],
        [b"INCR", b"notes:created"],
        [b"GET", b"missing"],
        [b"GET", b"binary"],
        [b"LRANGE", b"list", b"0", b"-1"],
        [b"BOOM"],
    ]
    for want, reply in zip(expected, replies):
        line = peer.reader.readline()
        assert line.startswith(b"*"), line
        args = []
        for _ in range(int(line[1:-2])):
            size = int(peer.reader.readline()[1:-2])
            args.append(peer.exact(size + 2)[:-2])
        assert args == want, (args, want)
        peer.sock.sendall(reply)


def check_redis():
    failures = []
    client, server = socket.socketpair()
    thread = serve(redis_session, server, failures)
    with stackdb.Redis(client) as cache:
        assert cache.command("PING") == "PONG"
        assert cache.command("INCR", "notes:created") == 5
        assert cache.command("GET", "missing") is None
        assert cache.command("GET", "binary") == b"he\r\no", "bulk replies are length-delimited, not line-delimited"
        assert cache.command("LRANGE", "list", 0, -1) == [b"a", 1]
        try:
            cache.command("BOOM")
        except stackdb.RedisError as error:
            assert str(error) == "ERR boom"
        else:
            raise AssertionError("an error reply must raise RedisError")
    thread.join(10)
    assert not failures, failures


def check_migration_names():
    directory = os.path.join(APP_ROOT, "migrations")
    os.makedirs(directory)
    for name in ("0002_add_tag.sql", "0001_create_notes.sql", "notes.txt", "3_short.sql", "0003_Upper.sql"):
        with open(os.path.join(directory, name), "w") as handle:
            handle.write("SELECT 1;\n")
    output = io.StringIO()
    with redirect_stdout(output):
        found = migrate.available()
    assert [version for version, _ in found] == ["0001_create_notes", "0002_add_tag"], found
    skipped = sorted(line for line in output.getvalue().splitlines() if '"skipped"' in line)
    assert len(skipped) == 3, skipped


def check_reload_filter():
    """Feed synthetic inotify records through a pipe into the dev server."""
    source = os.path.join(APP_ROOT, "src")
    migrations = os.path.join(APP_ROOT, "migrations")

    class FakeLibc:
        def inotify_add_watch(self, _fd, path, _mask):
            return {source.encode(): 21, migrations.encode(): 22}[path]

    def record(descriptor, mask, name=b""):
        padded = name + b"\0" * (16 - len(name)) if name else b""
        return devserver._EVENT.pack(descriptor, mask, 0, len(padded)) + padded

    read_end, write_end = os.pipe()
    os.set_blocking(read_end, False)
    watches = devserver.Watches.__new__(devserver.Watches)
    watches.libc = FakeLibc()
    watches.fd = read_end
    watches.directories = {}
    for directory in devserver.WATCHED:
        watches.arm(directory)
    assert watches.armed and set(watches.directories.values()) == {source, migrations}

    def changed(*records):
        os.write(write_end, b"".join(records))
        return watches.drain()

    assert changed(record(21, devserver.IN_CLOSE_WRITE, b"routes.py")) == {source}
    assert changed(record(22, devserver.IN_MOVED_TO, b"0002_tag.sql")) == {migrations}
    ignored = (b"notes.txt", b".routes.py.swp", b"routes.pyc", b"0002_tag.sql.tmp")
    assert changed(*(record(21, devserver.IN_CLOSE_WRITE, name) for name in ignored)) == set()
    assert changed(record(22, devserver.IN_CLOSE_WRITE, b"routes.py")) == set(), "code in migrations/ is not a migration"
    assert changed(record(99, devserver.IN_CLOSE_WRITE, b"routes.py")) == set(), "unknown descriptors are ignored"
    # A replaced directory is watched again and reported as changed.
    del watches.directories[21]
    watches.directories[31] = source
    assert changed(record(31, devserver.IN_IGNORED)) == {source}
    assert watches.directories == {22: migrations, 21: source}
    os.close(read_end)
    os.close(write_end)


check_scram_vector()
check_postgres()
check_redis()
check_migration_names()
check_reload_filter()
print("compose-stack-clients-ok")

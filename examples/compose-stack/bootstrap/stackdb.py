"""Standard-library PostgreSQL and Redis clients for the stack fixture.

The app image is the cached ``python:3.12-alpine`` base and this fixture installs
nothing, so it speaks both wire protocols directly. Only what the example needs
is implemented:

* PostgreSQL protocol 3.0 with SCRAM-SHA-256 (the image's default for TCP
  clients), MD5 or cleartext authentication; the extended query protocol with
  text parameters for application queries, and the simple query protocol for
  migration scripts. Values are returned as text, or ``None`` for SQL NULL.
* Redis RESP2 commands and replies.

Each HTTP request opens and closes its own connections, so a restarted database,
cache or service DNS record never leaves a stale pooled connection behind.
Passwords are used as given; SASLprep normalization is not applied, so keep
local fixture passwords ASCII.
"""

import base64
import hashlib
import hmac
import os
import secrets
import socket
import struct

PROTOCOL_VERSION = 196608  # 3.0
MAX_MESSAGE = 16 * 1024 * 1024
MAX_SCRAM_ITERATIONS = 1_000_000
MAX_REDIS_LINE = 64 * 1024


class PostgresError(Exception):
    """A server ErrorResponse; ``sqlstate`` is its five-character code."""

    def __init__(self, fields):
        self.fields = fields
        self.sqlstate = fields.get("C", "")
        super().__init__("%s %s: %s" % (fields.get("S", "ERROR"), self.sqlstate, fields.get("M", "")))


class ProtocolError(Exception):
    """The peer sent something this client does not understand."""


def scram_client_first(nonce, user=""):
    """Return (client-first-message, client-first-message-bare).

    PostgreSQL takes the user from the startup packet and ignores this name, so
    the default sends an empty one, as libpq does. ``user`` exists for RFC 7677
    test vectors.
    """
    name = user.replace("=", "=3D").replace(",", "=2C")
    bare = "n=%s,r=%s" % (name, nonce)
    return "n,," + bare, bare


def scram_client_final(password, client_first_bare, server_first, client_nonce):
    """Return (client-final-message, expected server signature in base64)."""
    attributes = {}
    for item in server_first.split(","):
        key, separator, value = item.partition("=")
        if not separator or len(key) != 1:
            raise ProtocolError("malformed SCRAM server-first message")
        attributes.setdefault(key, value)
    nonce = attributes.get("r", "")
    if not nonce.startswith(client_nonce) or len(nonce) <= len(client_nonce):
        raise ProtocolError("SCRAM server nonce does not extend the client nonce")
    try:
        salt = base64.b64decode(attributes["s"], validate=True)
        iterations = int(attributes["i"])
    except (KeyError, ValueError) as error:
        raise ProtocolError("SCRAM server-first message lacks a salt or iteration count") from error
    if not 1 <= iterations <= MAX_SCRAM_ITERATIONS:
        raise ProtocolError("SCRAM iteration count is out of range")
    salted = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt, iterations)
    client_key = hmac.new(salted, b"Client Key", "sha256").digest()
    stored_key = hashlib.sha256(client_key).digest()
    without_proof = "c=biws,r=" + nonce
    auth_message = ",".join((client_first_bare, server_first, without_proof)).encode("utf-8")
    signature = hmac.new(stored_key, auth_message, "sha256").digest()
    proof = bytes(a ^ b for a, b in zip(client_key, signature))
    server_key = hmac.new(salted, b"Server Key", "sha256").digest()
    server_signature = hmac.new(server_key, auth_message, "sha256").digest()
    final = without_proof + ",p=" + base64.b64encode(proof).decode("ascii")
    return final, base64.b64encode(server_signature).decode("ascii")


def _cstring(value):
    data = value.encode("utf-8")
    if b"\0" in data:
        raise ValueError("protocol strings cannot contain NUL")
    return data + b"\0"


def _parameter(value):
    if value is None:
        return struct.pack("!i", -1)
    if isinstance(value, bool):
        data = b"t" if value else b"f"
    elif isinstance(value, bytes):
        data = value
    else:
        data = str(value).encode("utf-8")
    return struct.pack("!i", len(data)) + data


def _error_fields(body):
    fields = {}
    for part in body.split(b"\0"):
        if part:
            fields[chr(part[0])] = part[1:].decode("utf-8", "replace")
    return fields


class Postgres:
    """One authenticated connection. Use as a context manager."""

    def __init__(self, sock, user, database, password):
        self.sock = sock
        self.reader = sock.makefile("rb")
        self._startup(user, database, password)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def close(self):
        try:
            self._send(b"X", b"")
        except OSError:
            pass
        self.reader.close()
        self.sock.close()

    def _send(self, kind, payload):
        self.sock.sendall(kind + struct.pack("!i", len(payload) + 4) + payload)

    def _read_exact(self, size):
        data = self.reader.read(size)
        if data is None or len(data) != size:
            raise ConnectionError("PostgreSQL closed the connection")
        return data

    def _read(self):
        kind = self._read_exact(1)
        (length,) = struct.unpack("!i", self._read_exact(4))
        if length < 4 or length > MAX_MESSAGE:
            raise ProtocolError("PostgreSQL message length is out of range")
        return kind, self._read_exact(length - 4)

    def _startup(self, user, database, password):
        payload = struct.pack("!i", PROTOCOL_VERSION) + _cstring("user") + _cstring(user)
        payload += _cstring("database") + _cstring(database) + b"\0"
        self.sock.sendall(struct.pack("!i", len(payload) + 4) + payload)
        nonce = client_first_bare = expected = None
        while True:
            kind, body = self._read()
            if kind == b"E":
                raise PostgresError(_error_fields(body))
            if kind == b"Z":
                return
            if kind != b"R":
                continue  # ParameterStatus, BackendKeyData and notices
            (code,) = struct.unpack("!i", body[:4])
            if code == 0:
                continue
            if code == 3:
                self._send(b"p", _cstring(password))
            elif code == 5:
                inner = hashlib.md5((password + user).encode("utf-8")).hexdigest()
                self._send(b"p", _cstring("md5" + hashlib.md5(inner.encode("ascii") + body[4:8]).hexdigest()))
            elif code == 10:
                mechanisms = [item.decode("ascii", "replace") for item in body[4:].split(b"\0") if item]
                if "SCRAM-SHA-256" not in mechanisms:
                    raise ProtocolError("PostgreSQL offered no supported SASL mechanism")
                nonce = base64.b64encode(secrets.token_bytes(18)).decode("ascii")
                first, client_first_bare = scram_client_first(nonce)
                data = first.encode("utf-8")
                self._send(b"p", _cstring("SCRAM-SHA-256") + struct.pack("!i", len(data)) + data)
            elif code == 11:
                if nonce is None:
                    raise ProtocolError("SASL continuation without a SASL start")
                final, expected = scram_client_final(password, client_first_bare, body[4:].decode("utf-8"), nonce)
                self._send(b"p", final.encode("utf-8"))
            elif code == 12:
                if expected is None or not hmac.compare_digest(body[4:].decode("utf-8"), "v=" + expected):
                    raise ProtocolError("PostgreSQL SCRAM server signature did not verify")
            else:
                raise ProtocolError("unsupported PostgreSQL authentication request %d" % code)

    def _results(self):
        """Read until ReadyForQuery; return rows of the last result set."""
        rows = []
        error = None
        while True:
            kind, body = self._read()
            if kind == b"T":
                rows = []
            elif kind == b"D":
                (count,) = struct.unpack("!h", body[:2])
                offset = 2
                row = []
                for _ in range(count):
                    (size,) = struct.unpack("!i", body[offset : offset + 4])
                    offset += 4
                    if size < 0:
                        row.append(None)
                    else:
                        row.append(body[offset : offset + size].decode("utf-8"))
                        offset += size
                rows.append(tuple(row))
            elif kind == b"E":
                error = PostgresError(_error_fields(body))
            elif kind == b"Z":
                if error is not None:
                    raise error
                return rows
            # ParseComplete, BindComplete, NoData, CommandComplete,
            # EmptyQueryResponse, notices and parameter status need no action.

    def execute(self, sql, params=()):
        """Run one statement with text parameters ($1, $2, ...)."""
        bind = b"\0\0" + struct.pack("!hh", 0, len(params)) + b"".join(_parameter(value) for value in params)
        self._send(b"P", b"\0" + _cstring(sql) + struct.pack("!h", 0))
        self._send(b"B", bind + struct.pack("!h", 0))
        self._send(b"D", b"P\0")
        self._send(b"E", b"\0" + struct.pack("!i", 0))
        self._send(b"S", b"")
        return self._results()

    def script(self, sql):
        """Run a parameterless script that may hold several statements."""
        self._send(b"Q", _cstring(sql))
        return self._results()


def connect_postgres(timeout=5.0):
    sock = socket.create_connection(
        (os.environ.get("PGHOST", "db"), int(os.environ.get("PGPORT", "5432"))), timeout=timeout
    )
    try:
        return Postgres(
            sock,
            os.environ.get("PGUSER", "postgres"),
            os.environ.get("PGDATABASE", os.environ.get("PGUSER", "postgres")),
            os.environ.get("PGPASSWORD", ""),
        )
    except BaseException:
        sock.close()
        raise


class RedisError(Exception):
    """A Redis error reply."""


class Redis:
    """One RESP2 connection. Use as a context manager."""

    def __init__(self, sock):
        self.sock = sock
        self.reader = sock.makefile("rb")

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def close(self):
        self.reader.close()
        self.sock.close()

    def command(self, *args):
        parts = [b"*%d\r\n" % len(args)]
        for arg in args:
            data = arg if isinstance(arg, bytes) else str(arg).encode("utf-8")
            parts.append(b"$%d\r\n%s\r\n" % (len(data), data))
        self.sock.sendall(b"".join(parts))
        return self._reply()

    def _reply(self):
        line = self.reader.readline(MAX_REDIS_LINE)
        if not line.endswith(b"\r\n"):
            raise ConnectionError("Redis closed the connection or sent an oversized line")
        kind, rest = line[:1], line[1:-2]
        if kind == b"+":
            return rest.decode("utf-8")
        if kind == b"-":
            raise RedisError(rest.decode("utf-8", "replace"))
        if kind == b":":
            return int(rest)
        if kind == b"$":
            size = int(rest)
            if size < 0:
                return None
            if size > MAX_MESSAGE:
                raise ProtocolError("Redis bulk reply is too large")
            data = self.reader.read(size + 2)
            if data is None or len(data) != size + 2 or not data.endswith(b"\r\n"):
                raise ConnectionError("Redis closed the connection mid-reply")
            return data[:-2]
        if kind == b"*":
            count = int(rest)
            return None if count < 0 else [self._reply() for _ in range(count)]
        raise ProtocolError("unexpected Redis reply type")


def connect_redis(timeout=5.0):
    sock = socket.create_connection(
        (os.environ.get("REDIS_HOST", "cache"), int(os.environ.get("REDIS_PORT", "6379"))), timeout=timeout
    )
    return Redis(sock)

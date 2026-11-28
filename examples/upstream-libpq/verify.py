"""Run lib/pq v1.12.3's own Linux Go tests in its disposable, healthy DockAir pg18 service."""

import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import shutil
import socket
import subprocess
import sys
import tarfile
import tempfile


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def docker(*args, **kwargs):
    return subprocess.run(["docker", *args], check=True, timeout=300, **kwargs)


def read_docker(*args):
    return docker(*args, capture_output=True, text=True).stdout.strip()


def run_in_guest(binary, *args):
    # go test -exec runs in the source directory of the package whose test binary it compiled.
    directory = Path(os.environ["DOCKAIR_LIBPQ_ROOT"]).resolve()
    source = directory / "source"
    relative = Path.cwd().relative_to(source)
    guest = os.environ["DOCKAIR_LIBPQ_GUEST"]
    require(re.fullmatch("[a-f0-9]{64}", guest), "invalid fixture guest")
    require(os.environ["DOCKER_HOST"] == "unix://" + str(directory / "docker.sock"), "foreign Docker endpoint")
    require(os.environ["DOCKER_CONFIG"] == str(directory / "client"), "foreign Docker configuration")
    require(binary.name.endswith(".test") and binary.is_file(), "expected a compiled Go test executable")
    with binary.open("rb") as executable:
        require(executable.read(6) == b"\x7fELF\x02\x01", "expected a little-endian Linux ELF64 test executable")
    dest = "/tmp/libpq-test-bin/" + binary.name
    docker("cp", str(binary), guest + ":" + dest)
    return subprocess.run(["docker", "exec", "--user", "postgres", "-e", "HOME=/tmp/libpq-home", "-e", "USER=postgres",
                           "-w", str(Path("/tmp/libpq-source") / relative), guest, dest, *args], timeout=255).returncode


def tree_hash(source):
    result = hashlib.sha256()
    for p in sorted(p for p in source.rglob("*") if p.is_file()):
        require(not p.is_symlink(), "unexpected source symlink")
        result.update(p.relative_to(source).as_posix().encode() + b"\0" + bytes([bool(p.stat().st_mode & 0o111)])
                      + hashlib.sha256(p.read_bytes()).digest())
    return result.hexdigest()


def verify(directory, project):
    source = directory / "source"
    expected = "ca7f65ee35f5cab1ccba0d573232dc60aafed9aaa8e5628e594f02c57aa72da5"
    require(tree_hash(source) == expected, "expected unchanged lib/pq v1.12.3 release tree and Git executable bits")
    require(re.fullmatch("libpq-[0-9a-f]{12}", project), "expected a fixture-specific Compose project")
    require(directory.stat().st_uid == os.getuid() and directory.stat().st_mode & 0o077 == 0, "private directory required")
    require((directory / "docker.sock").is_socket(), "expected the fixture socket")
    require(os.environ["DOCKER_HOST"] == "unix://" + str(directory / "docker.sock"), "foreign Docker endpoint")
    require(os.environ["DOCKER_CONFIG"] == str(directory / "client"), "foreign Docker configuration")
    require(json.loads(read_docker("info", "--format", "{{json .}}"))["OperatingSystem"] == "DockAir on macOS", "foreign engine")
    name = project + "-pg18-1"
    state, = json.loads(read_docker("inspect", name))
    labels = state["Config"]["Labels"]
    require(labels["com.dockair.compose.project"] == project and labels["com.dockair.compose.service"] == "pg18",
            "unexpected Compose service")
    require(state["State"]["Running"] and state["State"]["Health"]["Status"] == "healthy", "PostgreSQL is not ready")
    guest = state["Id"]
    require(re.fullmatch("[a-f0-9]{64}", guest), "invalid PostgreSQL container ID")
    require(state["NetworkSettings"]["Ports"]["5432/tcp"] == [{"HostIp": "127.0.0.1", "HostPort": "5432"}],
            "expected the upstream loopback binding")
    boot = read_docker("exec", guest, "cat", "/proc/sys/kernel/random/boot_id")
    print("Healthy upstream PostgreSQL", guest, boot, flush=True)
    docker("exec", guest, "sh", "-ec", "test ! -e /tmp/libpq-source; mkdir /tmp/libpq-test-bin /tmp/libpq-home; "
           "printf '\\n127.0.0.1 postgres postgres-invalid\\n' >> /etc/hosts")
    docker("cp", str(source), guest + ":/tmp/libpq-source")
    docker("exec", guest, "chown", "-R", "postgres:postgres", "/tmp/libpq-source", "/tmp/libpq-home")
    env = dict(os.environ, GOOS="linux", GOARCH="arm64", CGO_ENABLED="0", GOENV="off", GOWORK="off",
               GOTOOLCHAIN="local", GOPROXY="off", GOSUMDB="off", GOCACHE=str(directory / "go-cache"),
               DOCKAIR_LIBPQ_ROOT=str(directory), DOCKAIR_LIBPQ_GUEST=guest)
    runner = shlex.join([sys.executable, str(Path(__file__).resolve()), "exec"])

    def tests(label, args, success):
        path = directory / (label + ".jsonl")
        with path.open("x") as out, (directory / (label + ".stderr")).open("x") as err:
            result = subprocess.run(["go", "test", "-p", "1", "-count=1", "-timeout=4m", "-json", "-exec", runner, *args],
                                    cwd=source, env=env, stdout=out, stderr=err, timeout=360)
        events = [json.loads(line) for line in path.read_text().splitlines()]
        passes = [e for e in events if e.get("Action") == "pass" and e.get("Test")]
        skips = [e for e in events if e.get("Action") == "skip" and e.get("Test")]
        failures = [e for e in events if e.get("Action") == "fail" and e.get("Test")]
        print(label, "exit", result.returncode, "passed", len(passes), "skipped", len(skips),
              "failed", [e["Test"] for e in failures], flush=True)
        require((result.returncode == 0) == success, "unexpected Go result, see " + str(path))
        require(not skips, "a lib/pq test was skipped, see " + str(path))
        return passes, failures

    passed, _ = tests("libpq-full", ["./..."], True)
    expected_packages = {"github.com/lib/pq" + subdir for subdir in
                         ("", "/hstore", "/internal/pqsql", "/internal/pqtest", "/internal/pqtime", "/internal/pqutil")}
    require({e["Package"] for e in passed} == expected_packages, "upstream test package missing")
    require(sum("/" not in e["Test"] for e in passed) == 157, "incomplete top-level suite for the pinned release")
    require({"TestSimpleQuery", "TestQuoteIdentifier"} <= {e["Test"] for e in passed}, "upstream driver tests missing")
    query_test = source / "conn_test.go"
    original = query_test.read_bytes()
    query = b"have := pqtest.QueryRow[int](t, pqtest.MustDB(t), `select 1`)"
    require(original.count(query) == 1, "unexpected upstream query")
    try:
        query_test.write_bytes(original.replace(query, query.replace(b"select 1", b"select 42")))
        _, failures = tests("libpq-edited", ["-run", "^TestSimpleQuery$", "."], False)
        require([e["Test"] for e in failures] == ["TestSimpleQuery"], "expected the edited database assertion to fail")
        output = [json.loads(line).get("Output", "").strip()
                  for line in (directory / "libpq-edited.jsonl").read_text().splitlines()]
        require('have: map[string]int{"?column?":42}' in output and 'want: map[string]int{"?column?":1}' in output,
                "missing exact changed database response")
    finally:
        query_test.write_bytes(original)
    passes, _ = tests("libpq-restored", ["-run", "^TestSimpleQuery$", "."], True)
    require([e["Test"] for e in passes] == ["TestSimpleQuery"], "restored query did not pass")
    require(tree_hash(source) == expected, "upstream checkout changed")
    require(read_docker("exec", guest, "cat", "/proc/sys/kernel/random/boot_id") == boot, "PostgreSQL restarted")
    print("upstream-libpq-ok", flush=True)


def stage(archive, source):
    prefix = "pq-1f3e3d92865dd313b4e146968684d7e3836c76e8/"
    expected = "5ab4ce0c3ec248c75d0d8d5f9bd92e243cc8b216bbe20d8d36219cedc6baaba2"
    require(hashlib.sha256(archive.read_bytes()).hexdigest() == expected, "expected the pinned GitHub source archive")
    source.mkdir()
    with tarfile.open(archive) as packed:
        for member in packed:
            if member.name.rstrip("/") == prefix.rstrip("/"):
                continue
            require(member.name.startswith(prefix), "unexpected tar root")
            relative = Path(member.name[len(prefix):])
            require(not relative.is_absolute() and ".." not in relative.parts, "unexpected tar path")
            path = source / relative
            if member.isdir():
                path.mkdir(exist_ok=True, parents=True)
            else:
                require(member.isfile(), "unexpected tar entry")
                path.parent.mkdir(exist_ok=True, parents=True)
                path.write_bytes(packed.extractfile(member).read())
                path.chmod(member.mode & 0o777)


def qualify(archive):
    require(sys.platform == "darwin" and not os.environ.get("DOCKAIR_INIT_IMAGE"), "stock Apple Container required")
    directory = Path(tempfile.mkdtemp(prefix="dockair-upstream-pq-", dir="/private/tmp"))
    print("Evidence:", directory, flush=True)
    source = directory / "source"
    stage(archive, source)
    with socket.socket() as port:
        port.bind(("127.0.0.1", 5432))
    binary = Path(__file__).resolve().parents[2] / "bin/dockair"
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", binary], check=True)
    client = directory / "client"
    plugins = client / "cli-plugins"
    plugins.mkdir(parents=True)
    plugins.joinpath("docker-compose").symlink_to(shutil.which("docker-compose"))
    (client / "config.json").write_text('{"auths":{"dockair.invalid":{}}}')
    project = "libpq-" + secrets.token_hex(6)
    sock = directory / "docker.sock"
    endpoint = ["--socket", sock, "--data-dir", directory / "state"]
    compose = [binary, "compose", "--socket", sock, "-p", project, "-f", source / "compose.yaml"]
    env = {k: v for k, v in os.environ.items() if k in {"HOME", "USER", "LOGNAME", "PATH", "TMPDIR", "LANG"}}
    env.update(DOCKER_HOST="unix://" + str(sock), DOCKER_CONFIG=str(client), DOCKAIR_DEFAULT_NETWORK_ANCHOR="0")

    def command(*args):
        return subprocess.run(list(args), cwd=source, env=env, check=True, stdout=subprocess.PIPE,
                              text=True, timeout=200).stdout.strip()

    def inventory():
        queries = {"containers": ["ps", "-aq", "--no-trunc"], "volumes": ["volume", "ls", "--format", "{{.Name}}"],
                   "networks": ["network", "ls", "--format", "{{.ID}} {{.Name}}"],
                   "images": ["image", "ls", "--no-trunc", "--format", "{{.ID}} {{.Repository}}:{{.Tag}}"]}
        return {key: sorted(command("docker", *args).splitlines()) for key, args in queries.items()}

    (directory / "project").write_text(project)
    (directory / "go-cache").mkdir()
    command(binary, "start", *endpoint)
    before = None
    owned_image = None
    attempted = False
    try:
        require(json.loads(command("docker", "info", "--format", "{{json .}}"))["OperatingSystem"] == "DockAir on macOS",
                "foreign Docker endpoint")
        before = inventory()
        require(not before["containers"] and not before["volumes"], "expected a fresh gateway")
        (directory / "baseline.json").write_text(json.dumps(before))
        if not any(row.split(" ", 1)[1] in {"postgres:18", "docker.io/library/postgres:18"} for row in before["images"]):
            command("docker", "pull", "--platform=linux/arm64", "postgres:18")
            owned_image = json.loads(command("docker", "image", "inspect", "postgres:18"))[0]["Id"]
        pg = json.loads(command("docker", "image", "inspect", "postgres:18"))[0]
        require((pg["Os"], pg["Architecture"]) == ("linux", "arm64"), "expected the upstream ARM64 image")
        (directory / "image-id").write_text(pg["Id"])
        attempted = True
        (directory / "up.log").write_text(command(*compose, "up", "-d", "--wait", "pg18"))
        result = subprocess.run([sys.executable, Path(__file__).resolve(), "test", directory, project], env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=660)
        (directory / "suite.log").write_text(result.stdout)
        print(result.stdout, end="", flush=True)
        result.check_returncode()
    finally:
        try:
            if attempted:
                ids = command("docker", "ps", "-aq", "--no-trunc", "--filter", "label=com.dockair.compose.project=" + project)
                volumes = set()
                for identifier in ids.splitlines():
                    item = json.loads(command("docker", "inspect", identifier))[0]
                    require(item["Config"]["Labels"]["com.dockair.compose.project"] == project, "foreign service")
                    volumes.update(m["Name"] for m in item["Mounts"] if m["Type"] == "volume")
                command(*compose, "down")
                for volume in volumes.intersection(command("docker", "volume", "ls", "--format", "{{.Name}}").splitlines()):
                    require(volume not in before["volumes"], "refusing to remove pre-existing data")
                    command("docker", "volume", "rm", volume)
            if owned_image:
                current = json.loads(command("docker", "image", "inspect", "postgres:18"))[0]["Id"]
                require(current == owned_image, "refusing to remove a changed image reference")
                command("docker", "image", "rm", "postgres:18")
            if before is not None:
                after = inventory()
                (directory / "postflight.json").write_text(json.dumps(after))
                require(after == before, "Docker inventory changed")
        finally:
            command(binary, "stop", *endpoint)
            shutil.rmtree(directory / "go-cache")


if __name__ == "__main__":
    if len(sys.argv) > 2 and sys.argv[1] == "exec":
        sys.exit(run_in_guest(Path(sys.argv[2]), *sys.argv[3:]))
    if len(sys.argv) == 4 and sys.argv[1] == "test":
        verify(Path(sys.argv[2]).resolve(), sys.argv[3])
    elif len(sys.argv) == 2:
        qualify(Path(sys.argv[1]).resolve())
    else:
        sys.exit("usage: python3 examples/upstream-libpq/verify.py PATH_TO_LIBPQ_RELEASE_ARCHIVE")

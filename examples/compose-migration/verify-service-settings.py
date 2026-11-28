"""Verify Compose hostname, group_add and DNS settings inside stock Apple Container guests."""
import argparse
import errno
import json
import os
from pathlib import Path
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "runtime/pod"))
from verification_gateway import require, serve

IMAGE = "python:3.12-alpine"
DNS_IMAGE = "coredns/coredns:1.14.7"
PROTECTED = "/data/group-readable"

WORKLOAD = """
import json, os, pathlib, socket, stat, time
while not pathlib.Path('/tmp/check-file').exists():
    time.sleep(.05)
path = pathlib.Path('/data/group-readable')
report = dict(pid=os.getpid(), uid=os.geteuid(), gid=os.getegid(), groups=os.getgroups(), hostname=socket.gethostname())
try:
    info = path.stat()
    report['file'] = [info.st_uid, info.st_gid, stat.S_IMODE(info.st_mode)]
    report['content'] = path.read_text()
except OSError as error:
    report['errno'] = error.errno
pathlib.Path('/tmp/report.pending').write_text(json.dumps(report))
os.rename('/tmp/report.pending', '/tmp/report.json')
time.sleep(3600)
"""

WAIT_FILE = """
import pathlib, sys, time
path = pathlib.Path(sys.argv[1])
deadline = time.monotonic() + 15
while not path.exists():
    if time.monotonic() >= deadline: sys.exit('Timed out waiting for ' + str(path))
    time.sleep(.05)
print(path.read_text())
"""

# A single controlled A record on guest loopback. Only the expected question can return the test address.
DNS_SERVER = r"""
import pathlib, socket, struct, sys
server, domain, address = sys.argv[1:]
labels = [label.encode() for label in domain.split('.')]
question = b''.join(bytes([len(label)]) + label for label in labels) + b'\0\0\1\0\1'
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
    udp.bind((server, 53))
    udp.settimeout(45)
    pathlib.Path('/tmp/dns-ready').touch()
    while True:
        query, peer = udp.recvfrom(4096)
        end = query.find(b'\0', 12) + 5
        if end < 17 or end > len(query): continue
        asked = query[12:end]
        match = asked.lower() == question
        header = query[:2] + struct.pack('!5H', 0x8180 if match else 0x8183, 1, int(match), 0, 0)
        answer = b'\xc0\x0c' + struct.pack('!HHIH', 1, 1, 0, 4) + socket.inet_aton(address) if match else b''
        udp.sendto(header + asked + answer, peer)
        if match:
            pathlib.Path('/tmp/answered').write_text(domain)
            break
"""

LOOKUP = """
import json, os, pathlib, socket, sys, time
server, search, options, name, address = sys.argv[1:]
lines = [line.split('#')[0].split() for line in pathlib.Path('/etc/resolv.conf').read_text().splitlines()]
def values(key):
    return [value for line in lines if line[:1] == [key] for value in line[1:]]
servers = values('nameserver')
assert (servers == [server] if server else len(servers) == 1), (servers, server)
assert search in values('search') and set(options.split()).issubset(values('options')), lines
assert os.geteuid() == 1000
if not server:
    hosts = [line.split('#')[0].split()[1:] for line in pathlib.Path('/etc/hosts').read_text().splitlines()]
    assert all(name.rstrip('.') not in aliases for aliases in hosts), hosts
deadline = time.monotonic() + 20
while True:
    try:
        found = {record[4][0] for record in socket.getaddrinfo(name, None, socket.AF_INET, socket.SOCK_STREAM)}
    except socket.gaierror:
        if time.monotonic() >= deadline: raise
        time.sleep(.2)
        continue
    assert found == {address}, found
    break
print(json.dumps(dict(nameservers=servers, search=values('search'), options=values('options'), answer=address)))
"""


def verify(work, binary, client, managed):
    plugins = work / "client/cli-plugins"
    plugins.mkdir(parents=True)
    plugin = shutil.which("docker-compose")
    require(plugin, "The Docker Compose plugin is required")
    (plugins / "docker-compose").symlink_to(Path(plugin).resolve(strict=True))
    (plugins.parent / "config.json").write_text('{"auths":{"dockair.invalid":{}}}')
    env = {k: os.environ[k] for k in ("HOME", "PATH", "USER", "LANG", "LOGNAME", "TMPDIR") if k in os.environ}
    env.update(DOCKER_CONFIG=str(plugins.parent), DOCKER_HOST="unix://" + str(work / "docker.sock"),
               DOCKAIR_HOME=str(work / "state"), DOCKAIR_SOCKET=str(work / "docker.sock"),
               DOCKAIR_DEFAULT_NETWORK_ANCHOR="0")
    project = "settings-" + secrets.token_hex(4)
    model = work / "compose.json"
    cli = [binary if client == "dockair" else "docker", "compose", "-p", project, "-f", model]
    prefix = ("com.dockair" if client == "dockair" else "com.docker") + ".compose."
    scope = ["--filter", "label=" + prefix + "project=" + project]
    token = secrets.token_hex(16)
    service = {"image": IMAGE, "pull_policy": "never", "cpus": 1, "mem_limit": "256m", "user": "1000:1000",
               "network_mode": "bridge", "stop_grace_period": "1s", "command": ["python", "-c", WORKLOAD],
               "volumes": ["data:/data"]}
    config = {"services": {"app": service}, "volumes": {"data": {"driver_opts": {"type": "ext4"}}}}

    def run(*args, timeout=120):
        with subprocess.Popen(args, cwd=work, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, start_new_session=True, text=True) as process:
            try:
                stdout, stderr = process.communicate(timeout=timeout)
            except BaseException:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                process.wait(timeout=5)
                raise
        require(process.returncode == 0, f"{Path(args[0]).name} {args[1]} failed: {stderr[-1600:]}")
        return stdout.strip()

    def docker(*args):
        return run("docker", *args)

    def selected(*args):
        return docker(*args, *scope).split()

    def start():
        model.write_text(json.dumps(config))
        run(*cli, "up", "-d")
        ids = selected("ps", "-aq", "--no-trunc")
        require(len(ids) == 1, f"Expected one regular app container: {ids}")
        row, = json.loads(docker("inspect", ids[0]))
        require(row["State"]["Running"] and row["Config"]["Labels"][prefix + "service"] == "app",
                "Expected a running project app")
        require(row["Config"]["Hostname"] == service["hostname"], "Incorrect inspected hostname")
        for key, field in (("GroupAdd", "group_add"), ("Dns", "dns"), ("DnsSearch", "dns_search"), ("DnsOptions", "dns_opt")):
            require((row["HostConfig"].get(key) or []) == service.get(field, []), f"Incorrect inspected {key}")
        require(selected("volume", "ls", "-q") == [project + "_data"], "Expected one owned project volume")
        require(docker("exec", ids[0], "stat", "-f", "-c", "%t", "/data") == "ef53", "Expected a Linux ext filesystem")
        return row

    def check_file(cid, allowed):
        if allowed:
            create = ("import os, pathlib, sys; p=pathlib.Path(sys.argv[1]); "
                      "p.write_text(sys.argv[2]); os.chown(p,0,2345); os.chmod(p,0o640)")
            docker("exec", "-u", "0:0", cid, "python", "-c", create, PROTECTED, token)
        docker("exec", "-u", "0:0", cid, "touch", "/tmp/check-file")
        report = json.loads(docker("exec", cid, "python", "-c", WAIT_FILE, "/tmp/report.json"))
        require([report["pid"], report["uid"], report["gid"], report["hostname"]] == [1, 1000, 1000, service["hostname"]],
                f"Incorrect PID 1 identity: {report}")
        require((2345 in report["groups"]) == allowed and report.get("file") == [0, 2345, 0o640],
                f"Incorrect supplementary group or file metadata: {report}")
        if allowed:
            require(report.get("content") == token, "PID 1 could not read the group-owned file")
        else:
            require(report.get("errno") == errno.EACCES, f"PID 1 was not denied the retained file: {report}")
            require(docker("exec", "-u", "0:0", cid, "cat", PROTECTED) == token, "The volume lost its original contents")

    resources = [(("ps", "-aq", "--no-trunc"), ("rm", "-fv")),
                 (("network", "ls", "-q"), ("network", "rm")),
                 (("volume", "ls", "-q"), ("volume", "rm"))]

    def cleanup():
        errors = []
        try:
            run(*cli, "down", "--volumes", "--remove-orphans")
        except Exception as error:
            errors.append(str(error))
        for inventory, remove in resources:
            try:
                leftovers = selected(*inventory)
                if leftovers:
                    errors.append(f"Compose down retained {inventory[0]} resources {leftovers}")
                    docker(*remove, *leftovers)
                require(not selected(*inventory), f"Could not remove project {inventory[0]} resources")
            except Exception as error:
                errors.append(str(error))
        require(not errors, "\n".join(errors))

    evidence = []
    with serve(work, env, binary):
        docker("image", "inspect", IMAGE)
        if managed:
            docker("image", "inspect", DNS_IMAGE)
        require(not any(selected(*args) for args, _ in resources), "Expected an empty private project")
        try:
            previous = None
            for stage in (1, 2):
                server = f"127.0.0.{stage}"
                search = f"stage{stage}.{project}.test"
                options = [f"ndots:{stage}", "timeout:1", "attempts:1"]
                address = f"192.0.2.{stage}"
                service.update(hostname=f"{project}-{stage}", dns=[server], dns_search=[search], dns_opt=options)
                if stage == 1:
                    service["group_add"] = ["2345"]
                else:
                    del service["group_add"]
                row = start()
                cid = row["Id"]
                require(cid != previous, "Changing the service settings did not replace the guest")
                previous = cid
                check_file(cid, stage == 1)
                host = "record-" + secrets.token_hex(4)
                domain = host + "." + search
                docker("exec", "-d", "-u", "0:0", cid, "python", "-c", DNS_SERVER, server, domain, address)
                docker("exec", "-u", "0:0", cid, "python", "-c", WAIT_FILE, "/tmp/dns-ready")
                evidence.append(json.loads(docker("exec", cid, "python", "-c", LOOKUP, server, search,
                                                  " ".join(options), host, address)))
                require(docker("exec", "-u", "0:0", cid, "python", "-c", WAIT_FILE, "/tmp/answered") == domain,
                        "The guest resolver did not send the search-qualified question to the loopback server")
            if managed:
                # Release the built-in bridge before starting the project's managed network.
                run(*cli, "down")
                del service["dns"], service["network_mode"]
                options = ["ndots:0", "timeout:1", "attempts:1"]
                service["dns_opt"] = options
                config["networks"] = {"default": {"internal": True}}
                row = start()
                address = row["NetworkSettings"]["Networks"][project + "_default"]["IPAddress"]
                require(address, "Missing IP on the managed network")
                evidence.append(json.loads(docker("exec", row["Id"], "python", "-c", LOOKUP, "", search,
                                                  " ".join(options), "app.", address)))
        finally:
            original = sys.exc_info()[1]
            try:
                cleanup()
            except Exception as error:
                if original is None:
                    raise
                print("Additional teardown failure:", error, file=sys.stderr)
    return {"client": client, "pid1_uid": 1000, "group_read_before_recreate": True, "denied_after_recreate": True,
            "retained_ext4_file": True, "dns": evidence, "managed_network": managed, "cleanup": True}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--client", choices=("dockair", "docker"), required=True)
    parser.add_argument("--dockair", type=Path, default=ROOT / "bin/dockair")
    parser.add_argument("--managed-network", action="store_true", help="Also verify project DNS with cached CoreDNS")
    args = parser.parse_args()
    os.umask(0o077)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    work = Path(tempfile.mkdtemp(prefix="da-settings-", dir="/private/tmp"))
    try:
        result = verify(work, args.dockair.resolve(strict=True), args.client, args.managed_network)
    except BaseException:
        print("Private service settings diagnostics retained in", work, file=sys.stderr)
        raise
    shutil.rmtree(work)
    print(json.dumps(result))

#!/usr/bin/env python3
"""Run Docker Compose v5.8.0's original network-test fixture using cached ARM64 images and a private gateway.

The stock Apple Container service must already be running. For an installation with the pod bundle,
pass --installed-compose and --dockair PREFIX/bin/dockair. Source mode also accepts a locally built
signed PodSupervisor through --supervisor. The verifier retains private diagnostics on failure.
"""
import argparse
import hashlib
import http.client
import ipaddress
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

from verification_gateway import require, run, serve
from verify import PACKAGE, cached_image

ROOT = PACKAGE.parents[1]
FIXTURE_SHA = "197558e35d12a96cadaa36048f31a862ffdefe85dcc455ece3b91de11445f432"
IMAGES = {"mydb": "docker.io/library/mariadb:latest", "db": "docker.io/gtardif/sentences-db:latest",
          "web": "docker.io/gtardif/sentences-web:latest", "words": "docker.io/gtardif/sentences-api:latest"}
TARGETS = {"web": 80, "words": 8080}


def fixture_inputs(compose):
    require(hashlib.sha256(compose.read_bytes()).hexdigest() == FIXTURE_SHA,
            "--compose must be the unchanged Docker Compose v5.8.0 internal/e2e/fixtures/network-test/compose.yaml")
    store = Path.home() / "Library/Application Support/com.apple.container"
    refs = json.loads((store / "state.json").read_bytes())
    # Pre-existing snapshots keep first-use unpacking out of the shared stock store during this verification.
    pins = json.loads((PACKAGE / "Package.resolved").read_bytes())["pins"]
    sdk = next(p["state"]["version"] for p in pins if p["identity"] == "containerization")
    cached_image(store, refs, f"ghcr.io/apple/containerization/vminit:{sdk}")
    return {name: cached_image(store, refs, image)[1] for name, image in IMAGES.items()}


def wait_for_word(port, path):
    deadline = time.monotonic() + 120
    last = "no response"
    while time.monotonic() < deadline:
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
        try:
            conn.request("GET", path)
            response = conn.getresponse()
            body = response.read(65536)
            last = f"HTTP {response.status}"
            if response.status == 200:
                data = json.loads(body)
                if isinstance(data, dict) and isinstance(data.get("word"), str) and data["word"]:
                    return data["word"]
                last = "response did not contain a word"
        except (OSError, http.client.HTTPException, ValueError) as error:
            last = str(error)
        finally:
            conn.close()
        time.sleep(0.6)
    raise RuntimeError(f"127.0.0.1:{port}{path} never returned a JSON word: {last}")


def verify(work, compose, binary, supervisor, engine=False, installed_compose=False, live_follower=False, live_owner=False):
    digests = fixture_inputs(compose)
    if installed_compose:
        bundle = binary.resolve().parent / "dockair-pod"
        require((bundle / "SHA256SUMS").is_file() and (bundle / "host.py").is_file(),
                "--installed-compose requires --dockair PREFIX/bin/dockair from install.sh --with-pod")
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", binary], check=True)
    project = "netpod-" + secrets.token_hex(5)
    dbnet = project + "_dbnet"
    expected = {dbnet: ("dbnet", {"db", "words"}), "microservices": ("servicenet", {"web", "words"}),
                "closenamenet": ("closesnetworkname1", {"db"}), "closenamenet-2": ("closesnetworkname2", {"db"})}
    plugins = work / "docker-config/cli-plugins"
    plugins.mkdir(parents=True, mode=0o700)
    plugin = shutil.which("docker-compose")
    require(plugin, "Put the Docker Compose CLI plugin (docker-compose) on PATH")
    (plugins / "docker-compose").symlink_to(plugin)
    (plugins.parent / "config.json").write_text('{"auths":{"dockair.invalid":{}}}')
    env = {k: os.environ[k] for k in ("PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "DEVELOPER_DIR")
           if k in os.environ}
    env.update(DOCKER_HOST="unix://" + str(work / "docker.sock"), DOCKER_CONFIG=str(plugins.parent),
               DOCKAIR_HOME=str(work / "state"), DOCKAIR_SOCKET=str(work / "docker.sock"),
               DOCKAIR_DEFAULT_NETWORK_ANCHOR="0", PYTHONDONTWRITEBYTECODE="1")
    if not installed_compose and (supervisor or not (binary.resolve().parent / "dockair-pod/host.py").is_file()):
        env["DOCKAIR_POD_HOST"] = str(PACKAGE / "host.py")
    if engine or installed_compose:
        env["DOCKAIR_ENGINE_POD_PROJECT"] = project
        if supervisor:
            env["DOCKAIR_POD_SUPERVISOR"] = str(supervisor)
    args = ["-p", project, "-f", compose]
    pod = [binary, "compose", *args, "pod"]
    if installed_compose:
        up = [binary, "compose", *args, "up", "-d"]
        down = [binary, "compose", *args, "down", "--volumes"]
        lifecycle_client = "dockair compose"
    elif engine:
        up = ["docker", "compose", *args, "up", "--pull", "never", "-d"]
        down = ["docker", "compose", *args, "down", "--volumes"]
        lifecycle_client = "docker compose"
    else:
        up = [*pod, "up", "--project-networking", *(["--supervisor", supervisor] if supervisor else [])]
        down = [*pod, "down", "--volumes"]
        lifecycle_client = "dockair compose pod"

    def command(argv, **kwargs):
        return run(argv, env, **kwargs).stdout.decode().strip()

    def docker(*argv):
        return command(["docker", *argv])

    compose_version = docker("compose", "version", "--short")

    def guest(service, *argv):
        return docker("exec", project + "-" + service + "-1", *argv)

    def check_live_follower(ids, ports):
        # The Java API's VM initially has no followers. Exercise ordinary Docker
        # Compose create/start/rm separately so a create-time process start is visible.
        overlay = work / "observer.json"
        overlay.write_text(json.dumps({"services": {"observer": {
            "image": "python:3.12-alpine", "network_mode": "service:words", "command": ["sleep", "infinity"]
        }}}))
        extended = ["docker", "compose", *args, "-f", overlay]
        name = project + "-observer-1"
        try:
            command([*extended, "create", "--pull", "never", "--no-recreate", "observer"], timeout=240)
            row, = json.loads(docker("inspect", name))
            require(row["State"]["Status"] == "created" and row["HostConfig"]["NetworkMode"] == "container:" + ids["words"],
                    "Docker Compose create did not defer the added service on the expected owner")
            command([*extended, "start", "observer"], timeout=300)
            probe = """import json,socket,sys,urllib.request
with urllib.request.urlopen('http://127.0.0.1:8080/noun', timeout=5) as response:
    assert json.load(response)['word']
for host, port in [('db',5432),('web',80)]:
    with socket.create_connection((host,port),timeout=5): pass
print('ok')
"""
            require(docker("exec", name, "python", "-c", probe) == "ok",
                    "New follower could not use the Java API's loopback and both project networks")
            wait_for_word(ports["web"], "/words/noun")
        finally:
            if name in docker("ps", "-a", "--filter", "label=com.docker.compose.project=" + project,
                              "--format", "{{.Names}}").splitlines():
                command([*extended, "rm", "--stop", "--force", "observer"], timeout=180)

    def check_live_owner(first):
        ids, network_ids, endpoints, ports = first
        overlay = work / "owner.json"
        alias = "dockair-live-owner-alias"
        overlay.write_text(json.dumps({"services": {"ownerprobe": {
            "image": "python:3.12-alpine", "command": ["python", "-m", "http.server", "8765", "--bind", "0.0.0.0"],
            "networks": {"servicenet": {"aliases": [alias]}}}}}))
        extended = ["docker", "compose", *args, "-f", overlay]
        name = project + "-ownerprobe-1"
        address = None
        try:
            command([*extended, "create", "--pull", "never", "--no-recreate", "ownerprobe"], timeout=240)
            row, = json.loads(docker("inspect", name))
            require(row["State"]["Status"] == "created", "Owner create started its process")
            owner_id = row["Id"]
            command([*extended, "start", "ownerprobe"], timeout=300)
            row, = json.loads(docker("inspect", name))
            networks = row["NetworkSettings"]["Networks"]
            require(row["State"]["Running"] and set(networks) == {"microservices"},
                    "New independent owner did not join exactly one network")
            address = networks["microservices"]["IPAddress"]
            require(address and networks["microservices"]["NetworkID"] == network_ids["microservices"],
                    "New owner endpoint identity differs from the original network")
            originals = json.loads(docker("inspect", *(f"{project}-{service}-1" for service in IMAGES)))
            require({row["Config"]["Labels"]["com.docker.compose.service"]: row["Id"] for row in originals} == ids,
                    "Original service identities changed during enrollment")
            for network, (_, members) in expected.items():
                net, = json.loads(docker("network", "inspect", network))
                expected_ids = {ids[member] for member in members}
                if network == "microservices":
                    expected_ids.add(owner_id)
                require(net["Id"] == network_ids[network] and set(net["Containers"]) == expected_ids,
                        "Network identity or membership changed during owner enrollment")
                for member in members:
                    actual = ipaddress.IPv4Interface(net["Containers"][ids[member]]["IPv4Address"])
                    require(str(actual.ip) == endpoints[member, network], "Original endpoint changed")
            for service, target in TARGETS.items():
                require(docker("compose", *args, "port", service, str(target)) ==
                        "0.0.0.0:" + str(ports[service]), "Original port changed during enrollment")
            for host in ("ownerprobe", alias):
                hosts = guest("web", "getent", "hosts", host).splitlines()
                require(address in {line.split()[0] for line in hosts if line.split()},
                        "Connected peer did not resolve the new owner")
                # The upstream web image includes curl; retry until Python's HTTP listener is ready.
                deadline = time.monotonic() + 30
                while True:
                    probe = subprocess.run(["docker", "exec", project + "-web-1", "curl", "--fail", "--silent",
                                            "--max-time", "3", "http://" + host + ":8765/"],
                                           env=env, capture_output=True)
                    if probe.returncode == 0:
                        break
                    require(time.monotonic() < deadline, "Connected peer could not reach the new HTTP server")
                    time.sleep(0.5)
            guest("web", "curl", "--fail", "--silent", "--max-time", "4", "http://" + address + ":8765/")
            for service in ("db", "mydb"):
                guest(service, "bash", "-ec",
                      'if getent hosts "$1" || getent hosts "$2"; then exit 1; fi', "probe", "ownerprobe", alias)
                guest(service, "bash", "-ec", """limit=(timeout 4)
if timeout -t 1 true 2>/dev/null; then limit=(timeout -t 4); fi
"${limit[@]}" bash -ec 'exec 3<>/dev/tcp/127.0.0.1/5432'
set +e
"${limit[@]}" bash -c 'if exec 3<>"/dev/tcp/$1/8765"; then exit 25; else exit 26; fi' probe "$1"
rc=$?
[[ "$rc" = 26 || "$rc" = 124 || "$rc" = 137 || "$rc" = 143 ]] || exit 1
""", "probe", address)
            probe = """import socket,urllib.request
for host,port,path in [('web',80,'/words/noun'),('words',8080,'/noun')]:
    with urllib.request.urlopen('http://%%s:%%d%%s' %% (host,port,path),timeout=5) as response:
        assert response.status == 200
for host in ('db','mydb'):
    try: socket.getaddrinfo(host,None)
    except socket.gaierror as error: assert error.errno == socket.EAI_NONAME, error
    else: raise AssertionError('disjoint name resolved: '+host)
for ip,port in [(%r,5432),(%r,5432)]:
    try: connection=socket.create_connection((ip,port),timeout=4)
    except OSError: pass
    else:
        connection.close()
        raise AssertionError('disjoint endpoint reachable: '+ip)
print('ok')
""" % (endpoints["db", dbnet], endpoints["db", "closenamenet"])
            require(docker("exec", name, "python", "-c", probe) == "ok", "Owner network isolation failed")
        finally:
            if name in docker("ps", "-a", "--filter", "label=com.docker.compose.project=" + project,
                              "--format", "{{.Names}}").splitlines():
                command([*extended, "rm", "--stop", "--force", "ownerprobe"], timeout=180)
        require(address and snapshot() == first, "Original project changed across live owner create/start/rm")
        for host in ("ownerprobe", alias):
            guest("web", "sh", "-ec", 'if getent hosts "$1"; then exit 1; fi', "probe", host)
        guest("web", "sh", "-ec", 'rc=0; curl --silent --max-time 4 "http://$1:8765/" || rc=$?; '
              'test "$rc" = 7 || test "$rc" = 28', "probe", address)

    def snapshot():
        services = docker("compose", *args, "ps", "--services", "--status", "running").splitlines()
        require(set(services) == IMAGES.keys() and len(services) == 4, f"Expected four running services, got {services}")
        containers = json.loads(docker("inspect", *(f"{project}-{service}-1" for service in IMAGES)))
        rows = {row["Config"]["Labels"]["com.docker.compose.service"]: row for row in containers}
        ids = {service: row["Id"] for service, row in rows.items()}
        require(set(docker("compose", *args, "ps", "-q").splitlines()) == set(ids.values()),
                "Docker Compose did not discover the four inspected container IDs")
        require(rows["mydb"]["HostConfig"]["NetworkMode"] == "container:" + ids["db"],
                "Docker inspect lost mydb's shared namespace")
        require(rows["web"]["Config"]["Labels"].get("my-label") == "test", "web lost its upstream service label")
        selected = docker("network", "ls", "--filter", "label=com.docker.compose.project=" + project,
                          "--format", "{{.Name}}").splitlines()
        require(set(selected) == expected.keys(), f"Docker listed unexpected project networks: {selected}")
        nets = json.loads(docker("network", "inspect", *sorted(expected)))
        network_ids, endpoints = {}, {}
        for net in nets:
            name = net["Name"]
            logical, attached = expected[name]
            require(net["Labels"].get("com.docker.compose.project") == project and
                    net["Labels"].get("com.docker.compose.network") == logical, f"Wrong Compose labels on {name}")
            network_ids[name] = net["Id"]
            require(set(net["Containers"]) == {ids[s] for s in attached}, f"Wrong set of endpoints on {name}")
            for service in attached:
                cidr = ipaddress.IPv4Interface(net["Containers"][ids[service]]["IPv4Address"])
                require(not cidr.ip.is_loopback and not cidr.ip.is_unspecified, f"Invalid guest address on {name}")
                endpoint = rows[service]["NetworkSettings"]["Networks"][name]
                require(endpoint["NetworkID"] == net["Id"] and endpoint["IPAddress"] == str(cidr.ip),
                        f"Container and network inspect disagree on {service}'s {name} address")
                endpoints[(service, name)] = str(cidr.ip)
        require(len(set(network_ids.values())) == 4 and len(set(endpoints.values())) == len(endpoints),
                "Independent network or endpoint identities collide")
        bindings = {}
        for service, target in TARGETS.items():
            binding = docker("compose", *args, "port", service, str(target))
            match = re.fullmatch(r"0\.0\.0\.0:(\d+)", binding)
            require(match and 1 <= int(match[1]) <= 65535, f"Invalid {service} TCP publication: {binding}")
            require(command([*pod, "port", service, str(target)]) == binding, f"Pod port disagrees for {service}")
            listing = docker("compose", *args, "port", service).splitlines()
            require(f"{target}/tcp -> {binding}" in listing, f"Compose port listing omitted {service}'s publication")
            bindings[service] = int(match[1])
        require(len(set(bindings.values())) == 2, "Services share an automatic host port")
        for name, (_, attached) in expected.items():
            listed = docker("ps", "--no-trunc", "--filter", "network=" + name, "--format", "{{.ID}}").splitlines()
            require(set(listed) == {ids[s] for s in attached}, f"Docker's endpoint filter disagrees on {name}")
        return ids, network_ids, endpoints, bindings

    def check_name_conflict():
        other_project = project + "-second"
        other = [binary, "compose", "-p", other_project, "-f", compose, "pod"]
        attempt = subprocess.run([*other, "up", "--project-networking", *(["--supervisor", supervisor] if supervisor else [])],
                                 env=env, capture_output=True, timeout=300)
        if attempt.returncode == 0:
            command([*other, "down", "--volumes"])
            raise RuntimeError("A second project took an explicitly named network that was already in use")
        message = attempt.stderr.decode(errors="replace")
        require(any(name in message for name in ("closenamenet", "microservices")),
                "Competing project failed without identifying a conflicting network: " + message[-420:])
        require(not docker("ps", "-aq", "--filter", "label=com.docker.compose.project=" + other_project),
                "Conflicting project left a container behind")

    def check_guests(endpoints):
        for service in ("db", "words", "web"):
            addresses = set(re.findall(r"\binet ([0-9.]+)/", guest(service, "ip", "addr", "show")))
            require(guest(service, "sh", "-ec", "tr '\\000' '\\n' </proc/1/cmdline | head -n1") == "/.cz-init",
                    f"{service} did not start under the requested init process")
            for (owner, network), address in endpoints.items():
                if owner == service:
                    require(address in addresses, f"{service} lacks its reported {network} address {address}")
        identity = {s: guest(s, "sh", "-ec", "cat /proc/sys/kernel/random/boot_id; readlink /proc/self/ns/net")
                    for s in IMAGES}
        require(all(len(lines.splitlines()) == 2 for lines in identity.values()) and
                identity["db"] == identity["mydb"] and len({v.splitlines()[0] for v in identity.values()}) == 3,
                "Expected three Linux boots and a shared db/mydb network namespace")
        for source, target, network in (("mydb", "words", dbnet), ("words", "db", dbnet),
                                        ("web", "words", "microservices")):
            hosts = guest(source, "getent", "hosts", target).splitlines()
            require(endpoints[target, network] in {h.split()[0] for h in hosts if h.split()},
                    f"{source} could not resolve {target} on {network}")
        guest("mydb", "bash", "-ec", 'if getent hosts web; then exit 1; fi')
        # A real PostgreSQL server responds to this eight-byte SSLRequest with S or N.
        guest("mydb", "timeout", "5", "bash", "-ec",
              "exec 3<>/dev/tcp/127.0.0.1/5432; printf '\\000\\000\\000\\010\\004\\322\\026\\057' >&3; "
              'read -r -n1 response <&3; [[ "$response" = S || "$response" = N ]]')
        # Check positive reachability before the negative probe, using the same shell and TCP implementation.
        guest("mydb", "timeout", "5", "bash", "-ec", 'exec 3<>"/dev/tcp/$1/8080"', "probe", endpoints["words", dbnet])
        guest("mydb", "bash", "-ec",
              """set +e
timeout 4 bash -c 'if exec 3<>"/dev/tcp/$1/80"; then exit 25; else exit 26; fi' probe "$1"
rc=$?
[[ "$rc" = 26 || "$rc" = 124 ]] || { echo "unexpected direct web TCP result $rc" >&2; exit 1; }
""", "probe", endpoints["web", "microservices"])

    started = False
    try:
        with serve(work, env, binary):
            before = set(docker("network", "ls", "--format", "{{.Name}}").splitlines())
            require(before.isdisjoint(expected), "A fixture network name is already in use")
            started = True
            command(up, timeout=600)
            first = snapshot()
            ids, network_ids, endpoints, ports = first
            word = wait_for_word(ports["web"], "/words/noun")
            direct_word = wait_for_word(ports["words"], "/noun")
            check_guests(endpoints)
            check_name_conflict()
            if live_owner:
                check_live_owner(first)
            if live_follower:
                check_live_follower(ids, ports)
                require(snapshot() == first, "Original project changed across live follower create/start/rm")
        with serve(work, env, binary):
            require(snapshot() == first, "Container IDs, network identities, addresses or ports changed on restart")
            wait_for_word(ports["web"], "/words/noun")
            command(down)
            started = False
            require(not docker("compose", *args, "ps", "-aq"), "Down left Compose members running")
            after = set(docker("network", "ls", "--format", "{{.Name}}").splitlines())
            require(after.isdisjoint(expected), "Down left fixture networks visible through Docker")
            for port in ports.values():
                with socket.socket() as probe:
                    probe.settimeout(2)
                    require(probe.connect_ex(("127.0.0.1", port)) != 0, f"Down left host port {port} open")
        print(json.dumps({"fixture_sha256": FIXTURE_SHA, "images": digests, "docker_compose": compose_version,
                          "lifecycle_client": lifecycle_client,
                          "project": project, "member_ids": ids, "network_ids": network_ids,
                          "endpoints": {f"{s}/{n}": ip for (s, n), ip in endpoints.items()},
                          "tcp_ports": ports, "web_word": word, "direct_api_word": direct_word,
                          "shared_loopback_postgres": True,
                          **({"live_follower_joined_two_networks": True} if live_follower else {}),
                          **({"live_owner_network_isolation_and_removal": True} if live_owner else {}),
                          "disjoint_network_dns_and_tcp": True, "network_name_conflict_rejected": True,
                          "gateway_restart_stable": True, "down_clean": True}))
    finally:
        if started:
            # Preserve start/health errors and capture the original image logs before tearing down.
            try:
                for service in IMAGES:
                    with (work / (service + ".log")).open("wb") as log:
                        try:
                            subprocess.run([*pod, "logs", service], stdin=subprocess.DEVNULL, stdout=log,
                                           stderr=subprocess.STDOUT, env=env, timeout=15)
                        except subprocess.TimeoutExpired:
                            log.write(b"Timed out collecting this member's logs\n")
            finally:
                if engine or installed_compose:
                    with serve(work, env, binary):
                        command(down)
                else:
                    command(down)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compose", required=True, type=Path, help="path to the original v5.8.0 network-test compose.yaml")
    parser.add_argument("--dockair", type=Path, default=ROOT / "bin/dockair", help="signed DockAir CLI")
    parser.add_argument("--supervisor", type=Path, help="signed, locally prepared PodSupervisor")
    parser.add_argument("--live-follower", action="store_true",
                        help="use Docker Compose to add a service on the running Java API's two networks")
    parser.add_argument("--live-owner", action="store_true",
                        help="add and remove an independent service on one running project network")
    clients = parser.add_mutually_exclusive_group()
    clients.add_argument("--engine", action="store_true", help="start and remove the project with ordinary Docker Compose")
    clients.add_argument("--installed-compose", action="store_true",
                         help="start and remove the project with the installed DockAir Compose client and its adjacent bundle")
    options = parser.parse_args()
    if options.installed_compose and options.supervisor:
        parser.error("--installed-compose uses the installed supervisor; omit --supervisor")
    if options.live_follower and not options.engine:
        parser.error("--live-follower requires --engine to use the same Compose client throughout")
    if options.live_owner and not options.engine:
        parser.error("--live-owner requires --engine to use the same Compose client throughout")
    os.umask(0o077)
    def terminate(signum, _frame):
        raise SystemExit(128 + signum)
    signal.signal(signal.SIGTERM, terminate)
    directory = Path(tempfile.mkdtemp(prefix="da-net-", dir="/private/tmp"))
    try:
        verify(directory, options.compose.resolve(strict=True), options.dockair.resolve(strict=True),
               options.supervisor.resolve(strict=True) if options.supervisor else None, engine=options.engine,
               installed_compose=options.installed_compose, live_follower=options.live_follower,
               live_owner=options.live_owner)
    except BaseException:
        print("Private project-network diagnostics retained in", directory, file=sys.stderr)
        raise
    shutil.rmtree(directory)

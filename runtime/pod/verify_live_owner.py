"""Exercise an independently booted service on an already running project's bridge."""
import json
import socket
import time
import urllib.request

from verification_gateway import require
from verify_live_follower import session_probe


def verify_owner(model, project, run, compose, first, marker, restart_gateway):
    directory = model.parent / "worker-files"
    directory.mkdir()
    (directory / "proof.txt").write_text(marker)
    base = model.read_text()
    service = """
  worker:
    image: python:3.12-alpine
    command: ["python", "-m", "http.server", "8080", "--directory", "/srv"]
    ports: ["127.0.0.1::8080"]
    volumes: ["./worker-files:/srv:ro", "workerdata:/data"]
    networks:
      default:
        aliases: [worker-alias]
"""
    require(base.count("\nvolumes:\n") == 1, "Expected the PostgreSQL project's volumes section")
    expanded = base.replace("\nvolumes:\n", service + "\nvolumes:\n  workerdata:\n")
    model.write_text(expanded)
    sample = session_probe(model.parent, marker)
    before = sample()
    original_boot = run("docker", "exec", first["db"], "cat", "/proc/sys/kernel/random/boot_id").stdout.strip()
    network = project + "_default"

    def inspect_network():
        row, = json.loads(run("docker", "network", "inspect", network).stdout)
        require(row["Labels"]["com.docker.compose.project"] == project, "Unexpected project network")
        return row["Id"], {cid: item["IPv4Address"] for cid, item in row["Containers"].items()}

    original_net, original_endpoints = inspect_network()
    require(set(original_endpoints) == {first["db"]}, "Expected one original network endpoint")

    def assert_peer(port, cid, address):
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/proof.txt", timeout=5) as response:
            require(response.read().decode() == marker, "Host port reached an unexpected server")
        client = """import socket, sys, urllib.request
for alias in ["worker", "worker-alias"]:
    assert socket.gethostbyname(alias) == sys.argv[1]
    assert urllib.request.urlopen("http://" + alias + ":8080/proof.txt", timeout=5).read().decode() == sys.argv[2]
"""
        run("docker", "exec", first["app"], "python", "-c", client, address, marker)
        run("docker", "exec", cid, "python", "-c",
            "import socket; socket.create_connection(('db',5432),timeout=5).close()")
        require(sample() == before, "Adding a VM changed the app's PostgreSQL session")

    try:
        compose("up", "-d", "worker", timeout=420)
        cid = compose("ps", "-q", "worker").stdout.decode().strip()
        row, = json.loads(run("docker", "inspect", cid).stdout)
        require(row["State"]["Running"] and row["Config"]["Labels"]["com.docker.compose.project"] == project and
                row["HostConfig"]["NetworkMode"] == network, "New service did not start on the project network")
        boot = run("docker", "exec", cid, "cat", "/proc/sys/kernel/random/boot_id").stdout.strip()
        require(boot and boot != original_boot, "The new service needs its own VM")
        net, endpoints = inspect_network()
        require(net == original_net and endpoints.keys() == original_endpoints.keys() | {cid} and
                all(endpoints[k] == v for k, v in original_endpoints.items()), "Original endpoint identity changed")
        address = endpoints[cid].split("/")[0]
        port = int(row["NetworkSettings"]["Ports"]["8080/tcp"][0]["HostPort"])
        deadline = time.monotonic() + 45
        while True:
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{port}/proof.txt", timeout=3) as response:
                    require(response.read().decode() == marker, "Unexpected HTTP content")
                break
            except OSError:
                if time.monotonic() >= deadline:
                    raise
                time.sleep(0.25)
        assert_peer(port, cid, address)
        run("docker", "exec", cid, "sh", "-ec", 'printf %s "$1" > /data/previous', "sh", marker)
        restart_gateway()
        require(compose("ps", "-q", "worker").stdout.decode().strip() == cid and
                inspect_network() == (net, endpoints), "Gateway restart changed the new worker or the bridge")
        assert_peer(port, cid, address)
        run("docker", "rm", "-f", cid, timeout=240)
        require(inspect_network() == (net, original_endpoints), "Deleted worker still owns a network endpoint")
        absent = """import socket
for alias in ["worker", "worker-alias"]:
    try: socket.getaddrinfo(alias, 8080)
    except socket.gaierror as error:
        assert error.errno == socket.EAI_NONAME, error
    else: raise RuntimeError(alias + " still resolves")
assert socket.gethostbyname("db")
"""
        run("docker", "exec", first["app"], "python", "-c", absent)
        with socket.socket() as sock:
            sock.settimeout(2)
            require(sock.connect_ex(("127.0.0.1", port)) != 0, "Deleted worker still owns its host listener")
        require(sample() == before, "Removing a VM interrupted the existing SQL connection")
        compose("up", "-d", "worker", timeout=420)
        again = compose("ps", "-q", "worker").stdout.decode().strip()
        require(again and again != cid and
                run("docker", "exec", again, "cat", "/data/previous").stdout.decode() == marker,
                "Fresh worker failed to reclaim the retained named volume")
        require(sample() == before, "Recreating the independent worker interrupted the SQL connection")
        return {"independent_vm_added": True, "bidirectional_dns": True, "new_bind_and_volume": True,
                "dynamic_published_port": True, "worker_volume_survived_recreate": True, "same_live_sql_session": True}
    finally:
        # Leave the declaration in place until the worker and its volume are accounted for.
        result = compose("ps", "-a", "-q", "worker", check=False)
        if result.returncode == 0:
            for cid in result.stdout.decode().splitlines():
                row, = json.loads(run("docker", "inspect", cid).stdout)
                labels = row["Config"]["Labels"]
                require(labels["com.docker.compose.service"] == "worker" and labels["com.docker.compose.project"] == project,
                        "Unexpected independent worker ownership")
                run("docker", "rm", "-f", row["Id"], timeout=240)
            name = project + "_workerdata"
            volume = run("docker", "volume", "inspect", name, check=False)
            if volume.returncode == 0:
                row, = json.loads(volume.stdout)
                require(row["Labels"]["com.docker.compose.project"] == project and
                        row["Labels"]["com.docker.compose.volume"] == "workerdata", "Unexpected private volume ownership")
                run("docker", "volume", "rm", name)
            model.write_text(base)

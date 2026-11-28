"""Replace a service VM through the selected Compose client while PostgreSQL keeps serving."""
import json
import time
import urllib.request

from verification_gateway import require
from verify_live_follower import session_probe


def verify_network_change(model, project, run, client, marker, sql_client, restart_gateway):
    base = model.read_text()
    require(base.count("\nvolumes:\n") == 1, "Expected one top-level volumes section in the example")
    worker = """
  peer:
    image: python:3.12-alpine
    command: ["sleep", "infinity"]
    environment:
      PEER_REVISION: REVISION
    networks: [other]
  worker:
    image: python:3.12-alpine
    command: ["python", "-m", "http.server", "8080", "--directory", "/data"]
    depends_on: [peer]
    volumes: ["workerdata:/data"]
    ports: ["127.0.0.1::8080"]
    networks:
NETWORKS
networks:
  default: {}
  other: {}
  spare: {}
"""
    def write(networks, revision):
        endpoints = "".join(f"      {name}:\n        aliases: [worker-{revision}]\n" for name in networks)
        services = worker.replace(": REVISION\n", ": " + revision + "\n").replace("NETWORKS\n", endpoints)
        model.write_text(base.replace("\nvolumes:\n", services + "volumes:\n  workerdata:\n"))

    def compose(*args):
        return run(client, "compose", "-p", project, "-f", model, *args, timeout=540)

    def inspect(name):
        row, = json.loads(run("docker", "inspect", project + "-" + name + "-1").stdout)
        require(row["Config"]["Labels"]["com.docker.compose.project"] == project and
                row["Config"]["Labels"]["com.docker.compose.service"] == name and row["State"]["Running"],
                "Unexpected service identity or state: " + name)
        return row

    def boot(cid):
        return run("docker", "exec", cid, "cat", "/proc/sys/kernel/random/boot_id").stdout.decode().strip()

    def network(name):
        row, = json.loads(run("docker", "network", "inspect", project + "_" + name).stdout)
        require(row["Labels"]["com.docker.compose.project"] == project and
                row["Labels"]["com.docker.compose.network"] == name, "Unexpected network ownership")
        return row["Id"], {cid: item["IPv4Address"].split("/")[0] for cid, item in row["Containers"].items()}

    def eventually(action):
        deadline = time.monotonic() + 50
        while True:
            try:
                return action()
            except (OSError, RuntimeError):
                if time.monotonic() >= deadline:
                    raise
                time.sleep(0.3)

    active = ["default", "spare"]
    write(active, "first")
    # Compose may omit unused networks when loading the edited model for down.
    # All three networks have a member in this version, including the spare bridge.
    (model.parent / "cleanup-compose.yaml").write_text(model.read_text())
    compose("up", "-d")
    others = {s: inspect(s)["Id"] for s in ("db", "app", "peer")}
    original_boots = {s: boot(cid) for s, cid in others.items()}
    require(original_boots["db"] == original_boots["app"] != original_boots["peer"], "Incorrect initial VM layout")
    def sql(command, *values):
        result = run("docker", "exec", others["app"], "python", "-c", sql_client, command, *values)
        return json.loads(result.stdout)
    eventually(lambda: sql("select 1"))
    sql("create table installed_proof (value text)")
    sql("insert into installed_proof values ($1)", marker)
    sample = session_probe(model.parent, marker)
    original_session = sample()
    previous = inspect("worker")
    run("docker", "exec", previous["Id"], "sh", "-ec", 'printf %s "$1" > /data/marker', "sh", marker)
    networks = {name: network(name)[0] for name in ("default", "other", "spare")}
    static = {name: {cid: ip for cid, ip in network(name)[1].items() if cid != previous["Id"]} for name in networks}
    require(set(static["default"]) == {others["db"]} and set(static["other"]) == {others["peer"]} and
            not static["spare"], "Incorrect initial endpoint layout")

    def verify(peers, revision):
        row = inspect("worker")
        cid = row["Id"]
        port = int(row["NetworkSettings"]["Ports"]["8080/tcp"][0]["HostPort"])
        def host_http():
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/marker", timeout=4) as response:
                require(response.read().decode() == marker, "Replaced worker lost its volume marker")
        eventually(host_http)
        addresses = {}
        for name, expected_id in networks.items():
            net_id, endpoints = network(name)
            require(net_id == expected_id and {k: v for k, v in endpoints.items() if k != cid} == static[name] and
                    (cid in endpoints) == (name in peers), "Worker replacement changed the wrong endpoints: " + name)
            if name in peers:
                addresses[name] = endpoints[cid]
        require(set(row["NetworkSettings"]["Networks"]) == {project + "_" + name for name in peers},
                "Container inspection disagrees with the worker's network attachments")
        positive = """import socket,sys,urllib.request
for host in ('worker', 'worker-' + sys.argv[1]):
    assert socket.gethostbyname(host) == sys.argv[2]
    with urllib.request.urlopen('http://' + host + ':8080/marker',timeout=4) as response:
        assert response.read().decode() == sys.argv[3]
"""
        negative = """import socket,sys
for host in ('worker', 'worker-' + sys.argv[1]):
    try: socket.getaddrinfo(host,8080)
    except socket.gaierror as error: assert error.errno == socket.EAI_NONAME, error
    else: raise RuntimeError('disjoint service resolves ' + host)
try: s=socket.create_connection((sys.argv[2],8080),timeout=2)
except OSError: pass
else: s.close(); raise RuntimeError('reached a disjoint endpoint')
"""
        for name, member in (("default", "app"), ("other", "peer")):
            if name in addresses:
                eventually(lambda: run("docker", "exec", others[member], "python", "-c", positive,
                                       revision, addresses[name], marker))
            else:
                run("docker", "exec", others[member], "python", "-c", negative, revision, next(iter(addresses.values())))
            stale = {"first": [], "second": ["first"], "third": ["first", "second"]}[revision]
            if stale:
                withdrawn = """import socket,sys
for revision in sys.argv[1:]:
    try: socket.getaddrinfo('worker-' + revision,8080)
    except socket.gaierror as error: assert error.errno == socket.EAI_NONAME, error
    else: raise RuntimeError('retired alias still resolves: ' + revision)
"""
                eventually(lambda: run("docker", "exec", others[member], "python", "-c", withdrawn, *stale))
        for name, cid_original in others.items():
            current = inspect(name)
            require(current["Id"] == cid_original and boot(cid_original) == original_boots[name],
                    "Unrelated service was recreated: " + name)
            if name == "peer":
                require("PEER_REVISION=first" in current["Config"]["Env"], "Targeted up updated the worker's dependency")
        require(sample() == original_session, "PostgreSQL's original connection stopped serving")
        return cid, boot(cid), port

    incarnations = [verify(active, "first")]
    for sites, rev in ((["other"], "second"), (["default", "spare"], "third")):
        write(sites, rev)
        compose("up", "-d", "--no-deps", "worker")
        changed = verify(sites, rev)
        require(all(changed[0] != old[0] and changed[1] != old[1] for old in incarnations),
                "A network change must give this service a fresh container and VM")
        for old_id, _, _ in incarnations:
            require(run("docker", "inspect", old_id, check=False).returncode != 0, "Retired worker is still visible")
        incarnations.append(changed)
        restart_gateway()
        compose("up", "-d", "--no-deps", "worker")
        require(verify(sites, rev) == changed, "Restarting the gateway or repeating up changed a service")
    compose("down", "--volumes", "--remove-orphans")
    return {"worker_generations": len(incarnations), "volume_retained": True, "same_live_sql_session": True,
            "network_ids_stable": True, "zero_endpoint_network_reused": True, "dns_and_tcp_isolation": True,
            "published_http": True, "unselected_dependency_preserved": True, "repeat_up_and_gateway_restart": True}

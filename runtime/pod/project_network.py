"""Prepare a project generation with one private VM per network namespace."""
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess

from packaged_assets import runtime_binary
from verify import clone, require


@contextmanager
def startup_lock(pods):
    from host import private_dir
    private_dir(pods)
    fd = os.open(pods, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def stock_network_names():
    # A pod can run from prepared images with the stock service stopped.
    apple = shutil.which(os.environ.get("DOCKAIR_CONTAINER", "container"))
    if apple is None:
        return set()
    try:
        listing = subprocess.run([apple, "network", "list", "--format", "json"], capture_output=True, timeout=5)
    except subprocess.TimeoutExpired:
        return set()
    if listing.returncode:
        return set()
    rows = json.loads(listing.stdout)
    require(isinstance(rows, list) and all(isinstance(row, dict) and isinstance(row.get("id"), str)
            for row in rows), "Unexpected stock network listing")
    return {row["id"] for row in rows}


def live_network_names(peer):
    from host import generation, load, private_dir, private_file
    try:
        private_dir(peer)
        worker = peer / "worker.lock"
        private_file(worker)
        fd = os.open(worker, os.O_RDONLY | os.O_NOFOLLOW)
    except (FileNotFoundError, ValueError):
        return []
    with os.fdopen(fd, "rb") as lease:
        try:
            fcntl.flock(lease, fcntl.LOCK_SH | fcntl.LOCK_NB)
            return []
        except BlockingIOError:
            # The worker lease protects both a live VM and its startup transaction.
            try:
                if load(peer / "owner.json") != {"schema": 1, "id": peer.name}:
                    return []
                record = load(peer / "state.json")
                if record.get("projectNetworking") is not True or record.get("removing"):
                    return []
                path = generation(peer, record)
                if "projectNetworks" in record:
                    return record["projectNetworks"]
                # Reconnect to a generation started before names were recorded at reservation time.
                return load(path / "config.json")["projectNetworks"]
            except FileNotFoundError:
                # Down removes the generation before releasing its exclusive worker lease.
                if not (peer / "state.json").exists():
                    return []
                raise


def validate_network_names(names):
    reserved = {"bridge", "default", "dockair-default", "host", "none"}
    for name in names:
        require(name.lower() not in reserved, "Reserved network name: " + name)
    require(len({name.lower() for name in names}) == len(names), "Expected distinct project network names")


def check_network_names(state, names):
    from host import NAME
    requested = {name.lower() for name in names}
    for peer in state.parent.iterdir():
        if (peer == state or not NAME.fullmatch(peer.name) or not stat.S_ISDIR(peer.lstat().st_mode)
                or not (peer / "owner.json").exists()):
            continue
        for name in live_network_names(peer):
            require(name.lower() not in requested, f"Project {peer.name} already owns network {name}")
    for name in stock_network_names():
        require(name.lower() not in requested, "A stock network already uses " + name)


def prepare(plan, work, init, supervisor):
    # vmnet consults the signing identity of the client executable. Apple's
    # documented executable location also works for checkouts under Desktop.
    executable = work / "PodSupervisor"
    shutil.copyfile(supervisor, executable)
    executable.chmod(0o500)
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", executable], check=True)

    tools = work / "project-dns"
    tools.mkdir(mode=0o700)
    dns = tools / "project-dns"
    shutil.copyfile(runtime_binary("project-dns"), dns)
    dns.chmod(0o500)
    plan["projectDNSDirectory"] = str(tools)
    plan["projectInitfs"] = {}
    plan["projectDNSRoots"] = {}
    owners = [member["name"] for member in plan["members"] if member["namespaceOwner"] == member["name"]]
    for i, owner in enumerate(owners):
        boot = Path(plan["initfs"]) if i == 0 else work / f"init-{i}.ext4"
        if i:
            clone(init, boot)
        resolver = work / f"dns-{i}.ext4"
        clone(init, resolver)
        plan["projectInitfs"][owner] = str(boot)
        plan["projectDNSRoots"][owner] = str(resolver)
    return executable


def validate(members, networks, mem, available, allow_unused=False):
    names = {item["name"] for item in members}
    owners = {item["name"] for item in members if item["name"] == item.get("namespaceOwner")}
    require(owners and len(owners) * mem <= available, "Configured project VMs exceed available host memory")
    attached = set()
    for member in members:
        owner = member["namespaceOwner"]
        require(owner in names and owner in owners, "Unknown project network namespace owner")
        links = member.get("networkAttachments", [])
        ports = member.get("ports", [])
        require(isinstance(links, list) and isinstance(ports, list), "Invalid project network attachments or ports")
        require(member["name"] == owner or not links and not ports, "Shared namespace members cannot attach networks or publish ports")
        for link in links:
            require(link["name"] in networks, "Unknown project network attachment")
            attached.add(link["name"])
    require(allow_unused or attached == set(networks), "Project network is unused or missing")


def port(view, service, target):
    require(service in view["members"], "Unknown project service")
    matches = [p for p in view.get("publishedPorts", {}).get(service, [])
               if p["target"] == target and p["protocol"] == "tcp"]
    require(len(matches) == 1, "Service does not have one published binding for that TCP port")
    return f'{matches[0]["hostIP"]}:{matches[0]["published"]}'

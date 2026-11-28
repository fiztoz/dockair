"""Expose a live, ownership-checked view of the two processes inside each pod."""
import fcntl
import hashlib
import ipaddress
import os
from pathlib import Path
import stat
import time

from host import NAME, contact, generation, load, name, private_dir, private_file, require


def container_id(project, nonce, service):
    identity = "\0".join(("dockair-pod", project, nonce, service))
    return hashlib.sha256(identity.encode()).hexdigest()


def docker_mount(mount):
    volume = mount["kind"] == "ext4" or "volumeName" in mount
    writable = not mount["readOnly"]
    result = {"Type": "volume" if volume else "bind", "Source": mount["source"],
              "Destination": mount["destination"], "Mode": "rw" if writable else "ro",
              "RW": writable, "Propagation": "" if volume else "rprivate"}
    if volume:
        result.update(Name=mount.get("volumeName") or Path(mount["source"]).stem, Driver="local")
    return result


def engine_identities(record, observed):
    """Match either side of the single journaled transition against the supervisor's incarnations."""
    ids = dict(record["engineContainerIDs"])
    expected = {s: record.get("incarnations", {}).get(s, record["generation"]) for s in ids}
    if expected == observed:
        return ids
    journal = record.get("pendingFollower")
    if journal:
        service = journal["service"]
        if journal.get("operation") == "remove":
            del expected[service], ids[service]
        else:
            expected[service], ids[service] = journal["incarnation"], journal["engineID"]
        if expected == observed:
            return ids
    return None


def member_rows(state, record, details):
    project = state.name
    path = generation(state, record)
    config = load(path / "config.json")
    require(config["id"] == project, "Pod configuration belongs to another project")
    view = contact(path, {"op": "status"}, timeout=3)
    live = view["members"]
    nonce = record["generation"]
    created = int(path.stat().st_birthtime)
    members = config["members"]
    incarnations = {key: data.get("incarnation", nonce) for key, data in live.items()}
    engine = "engineContainerIDs" in config
    if engine:
        from engine_follower import stale_follower_owners
        from replace_provider import staged_member
        ids = engine_identities(record, incarnations)
        if ids is None:
            record = load(state / "state.json")
            ids = engine_identities(record, incarnations)
        require(ids is not None, "Supervisor member identities changed")
        pending = record.get("pendingFollower", {})
        committed = pending if (pending and pending.get("operation") != "remove"
                                and incarnations.get(pending["service"]) == pending["incarnation"]) else {}
        stale_owners = stale_follower_owners(record, committed)
        require(set(stale_owners).intersection(ids) == set(view.get("staleFollowers", [])),
                "Supervisor follower namespace bindings changed")
        boot = {m["name"]: m for m in members}
        added_owners = set(view.get("addedOwners", []))
        added_followers = set(view.get("addedFollowers", []))
        added = added_owners | added_followers
        require(added <= set(ids) and added_owners.isdisjoint(added_followers), "Supervisor member identities changed")
        members = []
        for service, cid in ids.items():
            incarnation = incarnations[service]
            if incarnation == nonce:
                require(service not in added and config["engineContainerIDs"].get(service) == cid,
                        "Boot Engine container identity changed")
                member = boot[service]
            else:
                member = staged_member(path, record, incarnation)
                owner = member["namespaceOwner"]
                require(member["name"] == service and member.get("engineID") == cid and owner in ids
                        and (owner == service) == (service in added_owners)
                        and (service in boot or service in added), "Missing enrolled Engine namespace or service identity")
            members.append(member)
    else:
        ids = {m["name"]: container_id(project, incarnations[m["name"]], name(m["name"])) for m in members}
    require(len(members) == len(ids) and set(ids) == set(live), "Supervisor member identities changed")
    require("projectNetworks" in config or len(members) == 2, "Expected a two-member loopback pod")
    provider = members[0]["name"] if members else None
    rows = []
    for member in members:
        service = member["name"]
        incarnation = incarnations[service]
        if incarnation != nonce and not engine:
            from replace_provider import staged_member
            # A replacement may publish its staging receipt after this reader opened the project record.
            if incarnation not in record.get("staged", {}):
                record = load(state / "state.json")
            member = staged_member(path, record, incarnation)
        meta = member.get("docker", {})
        pin = meta.get("imageID") or record["images"]["service:" + service]
        current = live[service]
        labels = dict(meta.get("labels", {}))
        labels.update({"com.docker.compose.project": project, "com.docker.compose.service": service,
                       "com.docker.compose.container-number": "1", "com.docker.compose.oneoff": "False"})
        if "configHash" in meta:
            labels["com.docker.compose.config-hash"] = meta["configHash"]
        command = member["command"]
        row = {"id": ids[service], "name": f"{project}-{service}-1", "project": project, "service": service,
               "generation": incarnation, "created": created if incarnation == nonce else
               int((path / ("replace-" + incarnation + ".json")).stat().st_birthtime), "image": meta.get("image", pin),
               "imageID": meta.get("imageID", pin), "labels": labels, "command": command,
               "state": {"error": "dead", "starting": "created", "replacing": "restarting"}.get(current["state"], current["state"]),
               "exitCode": current.get("exitCode") or 0, "restartCount": current.get("restartCount", 0),
               "mounts": [docker_mount(m) for m in member["mounts"]],
               "networkMode": "none" if service == provider else "container:" + ids[provider]}
        row["exposedPorts"] = meta.get("exposedPorts", [])
        if "engineContainerIDs" in config:
            row["engineManaged"] = True
            if current.get("runID"):
                row.update(runID=current["runID"], startedAt=current["startedAt"])
        if "projectNetworks" in config:
            owner = member["namespaceOwner"]
            if owner == service:
                endpoints = []
                for endpoint in view["endpoints"][service]:
                    network = endpoint["name"]
                    net_id = (config.get("engineNetworkIDs", {}).get(network) or
                              hashlib.sha256(("\0".join(("dockair-project-network", project, nonce, network))).encode()).hexdigest())
                    cidr = ipaddress.IPv4Interface(f'{endpoint["address"]}/{endpoint["prefixLength"]}')
                    endpoints.append(dict(endpoint, id=net_id, subnet=str(cidr.network),
                                          key=config["projectNetworkKeys"][network],
                                          endpointID=hashlib.sha256((net_id + ids[service]).encode()).hexdigest()))
                row.update(networkMode=endpoints[0]["name"] if endpoints else "none", endpoints=endpoints,
                           publishedPorts=view.get("publishedPorts", {}).get(service, []))
            else:
                owner_id = stale_owners.get(service, ids[owner]) if engine else ids[owner]
                row["networkMode"] = "container:" + owner_id
        if details:
            entry = meta.get("entrypoint", [])
            row.update(entrypoint=entry, args=command[len(entry):], environment=member["environment"],
                       user=member["user"], workingDir=member["workingDir"], restart=member.get("restart", "no"))
        rows.append(row)
    return rows


def project_rows(state, details):
    private_dir(state)
    # A query must not create state files or block the gateway behind a first-time supervisor build.
    for lock in ("project.lock", "worker.lock"):
        private_file(state / lock)
    flags = os.O_RDONLY | os.O_NOFOLLOW
    with os.fdopen(os.open(state / "project.lock", flags), "rb") as project_lock:
        deadline = time.monotonic() + 0.25
        while True:
            try:
                fcntl.flock(project_lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline or not (state / "state.json").exists():
                    return []
                time.sleep(0.01)
        require(load(state / "owner.json") == {"schema": 1, "id": state.name}, "Pod project identity changed")
        with os.fdopen(os.open(state / "worker.lock", flags), "rb") as worker:
            try:
                fcntl.flock(worker, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError:
                return member_rows(state, load(state / "state.json"), details)
            return []


def inventory(root, details):
    if not root.exists():
        return []
    private_dir(root)
    rows = []
    for state in sorted(root.iterdir()):
        if not NAME.fullmatch(state.name) or not stat.S_ISDIR(state.lstat().st_mode):
            continue
        try:
            rows.extend(project_rows(state, details))
        except (OSError, KeyError, TypeError, ValueError):
            # Stopping, interrupted or foreign projects cannot claim a Docker container identity.
            continue
    return rows

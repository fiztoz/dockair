"""Journal live Engine membership changes against the running supervisor's identities."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import secrets

from engine_images import cache_lock
from host import (SupervisorRejected, check_member_security, clone, contact, dockair_binary, external_volume_directory, generation, identify, load,
                  managed_volume, name, private_file, project_lock, recover_volume, require, resolve, running_engine_resources,
                  save, status, take_lease)
from replace_provider import collect_retired, files, owner_disks, staged_member


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def eligible_owners(members):
    owners = {m["namespaceOwner"] for m in members if m["name"] == m["namespaceOwner"]}
    for member in members:
        if any(m["destination"].split("/")[1] in ("dev", "proc", "sys") for m in member["mounts"]):
            owners.discard(member["namespaceOwner"])
    return owners


def topology(config, pins, bindings, kernel):
    scope = {k: v for k, v in config.items() if k not in ("members", "engineContainerIDs")}
    members, followers = {}, {}
    binds = dict(bindings)
    for item in config["members"]:
        service = item["name"]
        mounts = sorted(item["mounts"], key=lambda mount: mount["destination"])
        layout = [(m, binds.get(m["source"])) for m in mounts]
        members[service] = digest([dict(item, mounts=layout), pins["service:" + service]])
        if service != item["namespaceOwner"]:
            followers[service] = digest([item["namespaceOwner"], layout])
    return {"scope": digest([scope, kernel, pins["init"]]), "members": members, "followers": followers, "binds": binds}


def validate_update(record, config, service, previous, new, new_owner=False):
    old, desired = record.get("engineTopology", {}), config.get("engineTopology", {})
    require(old.get("followers", {}).keys() == desired.get("followers", {}).keys() and old["scope"] == desired.get("scope"),
            "Changing the namespace, mounts or VM configuration requires teardown")
    if new_owner:
        require(service in old["members"] and service not in old["followers"], "Replacement must own its namespace")
    else:
        require(service in old["followers"] and all(desired["binds"].get(k) == v for k, v in old["binds"].items()),
                "Changing the namespace, mounts or VM configuration requires teardown")
    require(old["members"].keys() == desired["members"].keys() and
            all(old["members"][k] == v for k, v in desired["members"].items() if k != service),
            "Other enrolled members changed during replacement")
    ids = record["engineContainerIDs"]
    require(previous != new and ids.get(service) in (previous, new)
            and dict(ids, **{service: new}) == config["engineContainerIDs"], "Engine container identity changed")


def receipts(state):
    ledger = state.parent.parent / "state.json"
    private_file(ledger)
    with ledger.open("rb") as stream:
        return json.load(stream)["EnginePodContainers"]


def check_receipts(state, service, previous, new, definition, owner_generation=None):
    rows = receipts(state)
    for cid in (previous, new):
        row = rows[cid]
        require(row["id"] == cid and row["project"] == state.name and row["service"] == service,
                "Engine replacement receipt belongs to another container")
    require(rows[previous].get("removed") is True and not rows[new].get("removed") and rows[new].get("pinned") is True,
            "Expected a removed predecessor and a visible pinned replacement")
    require(rows[new].get("replaces") == previous and digest(rows[new]["member"]) == definition,
            "Replacement does not match its Engine create receipt")
    if owner_generation is not None:
        require(rows[new].get("enrollment") == {"kind": "owner", "generation": owner_generation}
                and rows[new]["member"].get("namespaceOwner") == service and not rows[new].get("removingFollower"),
                "Owner replacement enrollment identity changed")
    return rows[new]


def stopped_followers(state, path, record, view, owner, new_id, follower_ids):
    """Fence every retained root, mount and Engine receipt against the exact stopped VM group."""
    advertised = view.get("replaceableOwnerGroups", {}).get(owner, [])
    require(sorted(advertised) == sorted(follower_ids), "Supervisor namespace follower roster changed")
    rows = receipts(state)
    require(rows[new_id].get("ownerFollowers", {}) == follower_ids, "Owner replacement follower receipt changed")
    if not follower_ids:
        require(owner in view.get("replaceableOwners", []), "Supervisor cannot replace this service in the current generation")
        return {}
    boot = load(path / "config.json")
    originals = {m["name"]: m for m in boot["members"]}
    result = {}
    for service, cid in follower_ids.items():
        nonce = record.get("incarnations", {}).get(service, record["generation"])
        live = view["members"].get(service, {})
        require(record["engineContainerIDs"].get(service) == cid and live.get("incarnation") == nonce
                and live.get("state") in ("exited", "created"), "Stop every enrolled namespace follower before replacement")
        if nonce == record["generation"]:
            require(boot["engineContainerIDs"].get(service) == cid, "Boot follower identity changed")
            member = originals[service]
        else:
            member = staged_member(path, record, nonce)
            require(member["engineID"] == cid, "Staged follower identity changed")
        row = rows.get(cid, {})
        require(member["name"] == service and member["namespaceOwner"] == owner and
                row.get("id") == cid and row.get("project") == state.name and row.get("service") == service
                and row["member"]["namespaceOwner"] == owner and not row.get("removingFollower"),
                "Owner replacement follower identity changed")
        root = Path(member["rootfs"])
        private_file(root)
        volumes = {}
        for mount in member["mounts"]:
            backing = Path(mount["source"])
            if "externalDirectory" in mount:
                require(external_volume_directory(state.parent.parent, mount["volumeName"], mount["externalDirectory"]) == backing,
                        "Follower external volume changed")
            elif mount["kind"] == "directory":
                require(backing.resolve(strict=True) == backing and backing.is_dir()
                        and identify(backing) == record["engineTopology"]["binds"][str(backing)],
                        "Follower bind directory was replaced during staging")
            else:
                ledger = load(state / "volumes.json")
                volume = backing.stem
                require(volume in ledger and not ledger[volume].get("deleting")
                        and recover_volume(state, volume, ledger[volume]) == backing, "Follower volume backing changed")
                volumes[str(backing)] = identify(backing)
        result[service] = {"engineID": cid, "incarnation": nonce, "root": identify(root),
                           "descriptor": digest(member), "definition": digest(row["member"]), "volumes": volumes}
    return result


def stale_follower_owners(record, committed):
    bindings = dict(record.get("staleFollowerOwners", {}))
    if committed.get("kind") == "owner":
        for service in committed.get("followers", {}):
            bindings.setdefault(service, committed["previousID"])
    elif "service" in committed:
        bindings.pop(committed["service"], None)
    return bindings


def replacement_mounts(state, path, store, record, config, original, member, view, receipt):
    """Keep existing VM attachments and check every newly authorized directory against its Docker create receipt."""
    service, owner = member["name"], member["namespaceOwner"]
    old_layout = record["engineTopology"]["followers"][service]
    desired = config["engineTopology"]
    if old_layout == desired["followers"][service]:
        return original["mounts"]
    require(owner == original["namespaceOwner"] and owner in view.get("liveBindOwners", []),
            "Changing follower mounts needs a running owner with live directory bind support")
    before = {m["destination"]: m for m in original["mounts"]}
    mounts = sorted(member["mounts"], key=lambda m: m["destination"])
    retained = [(m, desired["binds"].get(m["source"])) for m in mounts if m["destination"] in before]
    require(len(retained) == len(before) and digest([owner, retained]) == old_layout,
            "The replacement changed existing follower mounts")
    additions = [m for m in mounts if m["destination"] not in before]
    granted = receipt.get("liveBindIdentities", {})
    require(receipt.get("liveBindGeneration") == record["generation"], "The directory grant belongs to another VM generation")
    require(additions and set(granted) == {m["destination"] for m in additions},
            "Every new follower bind needs its original Docker create identity")
    result = list(original["mounts"])
    for mount in additions:
        require(set(mount) == {"kind", "source", "destination", "readOnly"} and mount["kind"] == "directory"
                and mount["destination"].split("/")[1] not in ("proc", "sys", "dev"),
                "Only explicit directory binds at new non-device destinations can be added to the follower")
        source = Path(mount["source"])
        def overlaps(other):
            other = Path(other)
            return other == source or other in source.parents or source in other.parents
        require(not any(overlaps(p) for p in (state.parent.parent, path, store)),
                "New directory bind overlaps private gateway, VM or image storage")
        require(not any(overlaps(m["source"]) and m["readOnly"] and not mount["readOnly"]
                        for m in original["mounts"] if m["kind"] == "directory"),
                "New writable bind overlaps a retained read-only share")
        identity = desired["binds"].get(str(source))
        require(identity == granted[mount["destination"]] and source.is_dir() and source.resolve(strict=True) == source
                and identify(source) == identity, "New follower bind directory changed since Docker create")
        result.append(dict(mount, directoryIdentity=identity))
    return result


def commit(state, path, record, journal):
    service, nonce = journal["service"], journal["incarnation"]
    member = staged_member(path, record, nonce)
    require(member["name"] == service and member["engineID"] == journal["engineID"], "Replacement identity changed")
    record.setdefault("incarnations", {})[service] = nonce
    record["engineContainerIDs"][service] = journal["engineID"]
    bindings = stale_follower_owners(record, journal)
    if bindings:
        record["staleFollowerOwners"] = bindings
    else:
        record.pop("staleFollowerOwners", None)
    record.update(fingerprint=journal["fingerprint"], images=journal["images"], engineTopology=journal["topology"])
    del record["pendingFollower"]
    save(state / "state.json", record)


def verify_sources(state, member, journal):
    if journal.get("operation") == "add":
        enrollment_receipt(state, journal)
    else:
        row = check_receipts(state, member["name"], journal["previousID"], journal["engineID"], journal["definition"],
                             owner_generation=journal.get("generation") if journal.get("kind") == "owner" else None)
        if journal.get("kind") != "owner":
            if "boundOwnerID" in journal:
                require(row.get("configuration", {}).get("HostConfig", {}).get("NetworkMode") == "container:" + journal["boundOwnerID"],
                        "Recreate the follower against the current owner container ID")
                require(row.get("enrollment") == {"ownerID": journal["boundOwnerID"], "generation": journal["generation"]},
                        "Replacement follower enrollment changed")
            require(row.get("liveBindIdentities", {}) == journal.get("liveBindIdentities", {}),
                    "The replacement's authorized directory identities changed during staging")
            if journal.get("liveBindIdentities"):
                require(row.get("liveBindGeneration") == journal["liveBindGeneration"], "The directory grant generation changed")
    for mount in member["mounts"]:
        if "externalDirectory" in mount:
            external_volume_directory(state.parent.parent, mount["volumeName"], mount["externalDirectory"])
        elif mount["kind"] == "directory":
            source = Path(mount["source"])
            require(source.resolve(strict=True) == source and source.is_dir()
                    and identify(source) == journal["topology"]["binds"][str(source)],
                    "Follower bind directory was replaced during staging")
        elif journal.get("kind") == "owner":
            disk = Path(mount["source"])
            volume = disk.stem
            ledger = load(state / "volumes.json")
            require(volume in ledger and not ledger[volume].get("deleting") and
                    recover_volume(state, volume, ledger[volume]) == disk and
                    identify(disk) == journal["volumeBackings"][str(disk)], "Owner volume backing changed during staging")


def reconcile(state, path, record):
    """Finish a journaled operation using the supervisor's actual incarnation after a lost helper or reply."""
    journal = record["pendingFollower"]
    service, nonce, expected = journal["service"], journal["incarnation"], journal["expected"]
    view = contact(path, {"op": "status"})
    if journal.get("operation") == "remove":
        return reconcile_removal(state, path, record, journal, view)
    if journal.get("operation") == "add":
        return reconcile_addition(state, path, record, journal, view)
    new_owner = journal.get("kind") == "owner"
    if new_owner:
        require(record["generation"] == journal["generation"], "Owner replacement generation changed")
    actual = view["members"][service]
    followers = journal.get("followers", {})
    follower_ids = {key: pin["engineID"] for key, pin in followers.items()}
    def verify_group():
        pins = stopped_followers(state, path, record, view, service, journal["engineID"], follower_ids)
        require(pins == followers, "Enrolled follower identity changed during owner replacement")
    if actual.get("incarnation") != nonce:
        pending = actual["state"] == "replacing" and nonce in view.get("retainedIncarnations", [])
        require(actual.get("incarnation") == expected and (actual["state"] in ("created", "exited") or pending)
                and (new_owner or service in view.get("replaceableFollowers", [])),
                "Member replacement has an unresolved live identity")
        member = staged_member(path, record, nonce)
        require(member["name"] == service and member["engineID"] == journal["engineID"], "Replacement identity changed")
        try:
            check_member_security(view, [member])
            verify_sources(state, member, journal)
            if new_owner:
                verify_group()
            elif "boundOwnerID" in journal:
                owner = member["namespaceOwner"]
                require(service in view.get("staleFollowers", []) and record["engineContainerIDs"][owner] == journal["boundOwnerID"]
                        and view["members"][owner]["incarnation"] == journal["expectedOwnerIncarnation"],
                        "Follower's replacement namespace owner changed")
        except (ValueError, OSError, KeyError):
            if not journal.get("submitted"):
                del record["pendingFollower"]
                save(state / "state.json", record)
                collect_retired(state, path, record, view)
            raise
        if not journal.get("submitted"):
            journal["submitted"] = True
            save(state / "state.json", record)
        try:
            request = {"op": "replace-owner" if new_owner else "replace-follower", "member": service,
                       "expectedIncarnation": expected, "incarnation": nonce, "replacement": member}
            if followers:
                request["expectedFollowers"] = {key: pin["incarnation"] for key, pin in followers.items()}
            if "expectedOwnerIncarnation" in journal:
                request["expectedOwnerIncarnation"] = journal["expectedOwnerIncarnation"]
            contact(path, request, timeout=180)
        except SupervisorRejected:
            view = contact(path, {"op": "status"})
            actual = view["members"][service]
            if (actual.get("incarnation") == expected and actual["state"] in ("created", "exited")
                    and isinstance(view.get("retainedIncarnations"), list) and nonce not in view["retainedIncarnations"]):
                del record["pendingFollower"]
                save(state / "state.json", record)
                collect_retired(state, path, record, view)
                raise
            if actual.get("incarnation") != nonce:
                raise
        else:
            view = contact(path, {"op": "status"})
    require(view["members"][service].get("incarnation") == nonce and view["members"][service]["state"] != "replacing"
            and (not new_owner or service in view.get("addedOwners", [])), "Member replacement has not committed")
    if followers:
        verify_group()
        require(followers.keys() <= set(view.get("staleFollowers", [])), "Supervisor has not fenced all old namespace bindings")
    elif "boundOwnerID" in journal:
        require(service not in view.get("staleFollowers", []) and service in view.get("addedFollowers", []),
                "Supervisor has not registered the new namespace binding")
    if followers or "boundOwnerID" in journal:
        member = staged_member(path, record, nonce)
        verify_sources(state, member, journal)
        if "boundOwnerID" in journal:
            owner = member["namespaceOwner"]
            require(view["members"][owner]["incarnation"] == journal["expectedOwnerIncarnation"]
                    and record["engineContainerIDs"][owner] == journal["boundOwnerID"], "Follower namespace owner changed")
    commit(state, path, record, journal)
    return view


def discard_preparation(state, path, record):
    # These names were reserved under action.lock before cloning and were never sent to the supervisor.
    preparation = record["preparingFollower"]
    nonce = preparation["owner"] if isinstance(preparation, dict) else preparation
    require(nonce not in record.get("staged", {}) and "pendingFollower" not in record,
            "Follower preparation overlaps a published stage")
    reserved = list(files(path, nonce))
    if isinstance(preparation, dict):
        reserved.extend(owner_disks(path, nonce).values())
    for file in reserved:
        if os.path.lexists(file):
            private_file(file)
            file.unlink()
    del record["preparingFollower"]
    save(state / "state.json", record)


def enrollment_receipt(state, journal):
    rows = receipts(state)
    cid, service = journal["engineID"], journal["service"]
    row = rows.get(cid, {})
    if journal.get("kind") == "owner":
        enrollment = {"generation": journal["generation"], "kind": "owner"}
        require(journal["owner"] == service, "Independent Engine owner identity changed")
    else:
        owner_id = journal["ownerID"]
        current_owner_id = journal.get("currentOwnerID", owner_id)
        owner = rows.get(current_owner_id, {})
        require(owner.get("id") == current_owner_id and owner.get("project") == state.name and
                owner.get("service") == journal["owner"] and not owner.get("removed"), "Namespace owner identity changed")
        enrollment = {"generation": journal["generation"], "ownerID": owner_id}
    boot_removal = ("currentOwnerID" in journal and journal["operation"] == "remove"
                    and journal["incarnation"] == journal["generation"])
    require(row.get("id") == cid and row.get("service") == service and row.get("project") == state.name
            and not row.get("removed") and (boot_removal or (row.get("pinned") is True and row.get("enrollment") == enrollment))
            and row["member"].get("namespaceOwner") == journal["owner"], "Engine follower enrollment identity changed")
    if journal["operation"] == "remove":
        require(row.get("removingFollower") is True, "Missing Engine follower removal receipt")
    else:
        require(not row.get("replaces") and not row.get("removingFollower") and
                digest(row["member"]) == journal["definition"], "New follower does not match its Engine create receipt")


def stage(state, path, record, member, root, journal, init=None):
    nonce = journal["incarnation"]
    disk, descriptor = files(path, nonce)
    support = owner_disks(path, nonce) if init is not None else {}
    require(not any(os.path.lexists(file) for file in (disk, descriptor, *support.values())), "Member staging path is occupied")
    record["preparingFollower"] = {"owner": nonce} if support else nonce
    save(state / "state.json", record)
    try:
        clone(root, disk)
        for file in support.values():
            clone(init, file)
        if support:
            mounts = []
            for mount in member["mounts"]:
                if mount["kind"] == "ext4":
                    backing = managed_volume(state, mount, disk, path / "PodSupervisor", dockair_binary())
                    journal.setdefault("volumeBackings", {})[str(backing)] = identify(backing)
                    mount = dict(mount, source=str(backing))
                    del mount["noCopy"]
                mounts.append(mount)
            member = dict(member, mounts=mounts)
        save(descriptor, dict(member, rootfs=str(disk), engineID=journal["engineID"]))
    except BaseException:
        discard_preparation(state, path, record)
        raise
    del record["preparingFollower"]
    record.setdefault("staged", {})[nonce] = {"disk": identify(disk), "descriptor": identify(descriptor)}
    if support:
        record["staged"][nonce]["ownerDisks"] = {key: identify(file) for key, file in support.items()}
    record["pendingFollower"] = journal
    save(state / "state.json", record)


def locked_generation(state, expected_generation=None):
    lease = take_lease(state, shared=True)
    if lease is not None:
        os.close(lease)
        raise ValueError("Cannot change a follower in a stopped project")
    record = load(state / "state.json")
    if expected_generation is not None:
        require(record["generation"] == expected_generation, "Project generation identity changed")
    path = generation(state, record)
    if "preparingFollower" in record:
        discard_preparation(state, path, record)
    if "pendingFollower" in record:
        view = reconcile(state, path, record)
        collect_retired(state, path, record, view)
    return record, path


def validate_grants(path, member, record=None):
    """The running VM can only expose filesystems that it received during boot."""
    boot = load(path / "config.json")
    originals = boot["members"]
    owner = member["namespaceOwner"]
    if record and owner in record.get("incarnations", {}):
        candidate = staged_member(path, record, record["incarnations"][owner])
        require(candidate["name"] == candidate["namespaceOwner"] == owner
                and record["engineContainerIDs"][owner] == candidate["engineID"], "Enrolled owner identity changed")
        originals = [candidate]
    for mount in member["mounts"]:
        require(mount["kind"] == "directory" and mount["destination"].split("/")[1] not in ("dev", "proc", "sys"),
                "New followers can mount directories already shared with their namespace owner")
        def grants(existing):
            return (all(existing.get(k) == mount.get(k) for k in ("kind", "source", "volumeName", "externalDirectory"))
                    and (mount["readOnly"] or not existing["readOnly"]))
        require(any(grants(existing) for original in originals if original["namespaceOwner"] == owner
                    for existing in original["mounts"]), "Directory or requested access was not enrolled on this VM")


def reconcile_addition(state, path, record, journal, view):
    service, nonce = journal["service"], journal["incarnation"]
    owner = journal["owner"]
    new_owner = journal.get("kind") == "owner"
    if new_owner:
        require(view.get("supportsOwnerEnrollment") is True and record["generation"] == journal["expected"],
                "Supervisor generation can no longer enroll a namespace owner")
    else:
        require(owner in view.get("enrollableOwners", []) and
                view["members"][owner].get("incarnation") == journal["expected"], "Namespace owner incarnation changed")
    actual = view["members"].get(service)
    if actual is None or actual.get("state") == "replacing":
        member = staged_member(path, record, nonce)
        require(member["name"] == service and member["engineID"] == journal["engineID"], "New follower identity changed")
        try:
            check_member_security(view, [member])
            verify_sources(state, member, journal)
        except (ValueError, OSError, KeyError):
            if not journal.get("submitted"):
                del record["pendingFollower"]
                save(state / "state.json", record)
                collect_retired(state, path, record, view)
            raise
        if not journal.get("submitted"):
            journal["submitted"] = True
            save(state / "state.json", record)
        try:
            contact(path, {"op": "add-owner" if new_owner else "add-follower", "member": service,
                           "expectedIncarnation": journal["expected"],
                           "incarnation": nonce, "replacement": member}, timeout=180)
        except SupervisorRejected:
            view = contact(path, {"op": "status"})
            if (service not in view["members"] and isinstance(view.get("retainedIncarnations"), list)
                    and nonce not in view["retainedIncarnations"]):
                del record["pendingFollower"]
                save(state / "state.json", record)
                collect_retired(state, path, record, view)
                raise
            if view["members"].get(service, {}).get("incarnation") != nonce:
                raise
        else:
            view = contact(path, {"op": "status"})
    require(service in view.get("addedOwners" if new_owner else "addedFollowers", [])
            and view["members"][service].get("incarnation") == nonce
            and view["members"][service]["state"] != "replacing", "Member addition has not committed")
    record.get("removedFollowers", {}).pop(service, None)
    commit(state, path, record, journal)
    return view


def add(args, spec, new_owner=False):
    state, service, cid = args.state_dir, name(args.service), args.engine_id
    require(spec.get("id") == state.name and spec.get("engineContainerIDs", {}).get(service, {}).get("pinned") is True,
            "New follower requires its Engine image pin")
    with cache_lock(state, shared=True) as base:
        require(base is not None, "Missing Docker container image pin cache")
        config, init, roots, pins, fingerprint = resolve(running_engine_resources(spec, state), args.store.resolve(strict=True), base)
        with project_lock(state) as lock:
            record, path = locked_generation(state)
            member = next(m for m in config["members"] if m["name"] == service)
            owner = member["namespaceOwner"]
            ids = record["engineContainerIDs"]
            require(record["generation"] == args.generation and ((owner == service) if new_owner else
                    (owner != service and ids.get(owner) == args.owner_engine_id))
                    and dict(ids, **{service: cid}) == config["engineContainerIDs"], "Engine container identity changed")
            view = contact(path, {"op": "status"})
            roster = "addedOwners" if new_owner else "addedFollowers"
            if service in ids:
                require(ids[service] == cid and record["fingerprint"] == fingerprint and service in view.get(roster, []),
                        "Member name already enrolled with different configuration")
                return status(state, record, view)
            capable = view.get("supportsOwnerEnrollment") is True if new_owner else owner in view.get("enrollableOwners", [])
            require(capable and service not in view["members"] and len(ids) < 32, "Supervisor cannot enroll this service")
            old, desired = record["engineTopology"], config["engineTopology"]
            binds_unchanged = all(desired["binds"].get(k) == v for k, v in old["binds"].items())
            require(old["scope"] == desired["scope"] and binds_unchanged and
                    {k: v for k, v in desired["members"].items() if k != service} == old["members"] and
                    {k: v for k, v in desired["followers"].items() if k != service} == old["followers"] and
                    (service in desired["followers"]) != new_owner, "Other members, mounts or VM configuration changed during enrollment")
            if not new_owner:
                require(old["binds"] == desired["binds"], "Other members or mounts changed during enrollment")
                validate_grants(path, member, record)
            nonce = secrets.token_hex(12)
            journal = {"operation": "add", "service": service, "engineID": cid, "owner": owner,
                       "generation": args.generation, "incarnation": nonce,
                       "definition": digest(next(m for m in spec["members"] if m["name"] == service)),
                       "images": pins, "fingerprint": fingerprint, "topology": desired}
            if new_owner:
                journal.update(kind="owner", expected=args.generation)
            else:
                journal.update(ownerID=args.owner_engine_id, expected=view["members"][owner]["incarnation"])
            enrollment_receipt(state, journal)
            collect_retired(state, path, record, view)
            fcntl.flock(lock, fcntl.LOCK_SH)
            stage(state, path, record, member, roots[service], journal, init=init if new_owner else None)
            view = reconcile(state, path, record)
            fcntl.flock(lock, fcntl.LOCK_EX)
            collect_retired(state, path, record, view)
            return status(state, record, view)


def remaining_members(path, record, removed):
    boot = {m["name"]: m for m in load(path / "config.json")["members"]}
    for service in record["engineContainerIDs"]:
        if service == removed:
            continue
        nonce = record.get("incarnations", {}).get(service)
        yield staged_member(path, record, nonce) if nonce is not None else boot[service]


def reconcile_removal(state, path, record, journal, view):
    cid, service, nonce = journal["engineID"], journal["service"], journal["incarnation"]
    new_owner = journal.get("kind") == "owner"
    require(record["generation"] == journal["generation"] and record["engineContainerIDs"][service] == cid,
            "Member removal identity changed")
    remaining = list(remaining_members(path, record, service))
    if new_owner:
        require(not any(member["namespaceOwner"] == service for member in remaining),
                "Remove the enrolled owner's namespace followers before removing its VM")
    else:
        require(record["engineContainerIDs"][journal["owner"]] == journal.get("currentOwnerID", journal["ownerID"])
                and ("currentOwnerID" not in journal or record.get("staleFollowerOwners", {}).get(service) == journal["ownerID"]),
                "Follower removal identity changed")
        if "currentOwnerID" in journal:
            require(view["members"][journal["owner"]]["incarnation"] == record["incarnations"][journal["owner"]],
                    "Follower removal owner incarnation changed")
    enrollment_receipt(state, journal)
    if service in view["members"] or nonce in view.get("retainedIncarnations", []):
        if service in view["members"]:
            actual = view["members"][service]
            removable_states = ("exited", "created", "removing", "error") if new_owner else ("exited", "created", "replacing", "removing")
            roster = "staleFollowers" if "currentOwnerID" in journal else ("addedOwners" if new_owner else "addedFollowers")
            require(service in view.get(roster, [])
                    and actual.get("incarnation") == nonce
                    and actual["state"] in removable_states, "Stop the added service before removal")
        contact(path, {"op": "remove-owner" if new_owner else "remove-follower",
                       "member": service, "expectedIncarnation": nonce}, timeout=180)
        view = contact(path, {"op": "status"})
    require(service not in view["members"] and isinstance(view.get("retainedIncarnations"), list)
            and nonce not in view["retainedIncarnations"], "Follower removal has not detached its disk")
    del record["engineContainerIDs"][service], record["images"]["service:" + service]
    record.get("incarnations", {}).pop(service, None)
    record.get("staleFollowerOwners", {}).pop(service, None)
    topology = record["engineTopology"]
    del topology["members"][service]
    binds = {mount["source"] for member in remaining for mount in member["mounts"] if mount["kind"] == "directory"}
    topology["binds"] = {k: v for k, v in topology["binds"].items() if k in binds}
    if new_owner:
        tombstone = {"id": cid, "kind": "owner"}
    else:
        del topology["followers"][service]
        tombstone = {"id": cid, "ownerID": journal["ownerID"]}
    record.setdefault("removedFollowers", {})[service] = tombstone
    record["fingerprint"] = None
    del record["pendingFollower"]
    save(state / "state.json", record)
    return view


def remove(args, new_owner=False):
    state, service, cid = args.state_dir, name(args.service), args.engine_id
    with project_lock(state) as lock:
        record, path = locked_generation(state)
        require(record["generation"] == args.generation, "Project generation changed")
        view = contact(path, {"op": "status"})
        identity = {"kind": "owner"} if new_owner else {"ownerID": args.owner_engine_id}
        if record.get("removedFollowers", {}).get(service) == dict(identity, id=cid):
            require(service not in record["engineContainerIDs"] and service not in view["members"], "Follower name was reused")
            return status(state, record, view)
        stale_owner = record.get("staleFollowerOwners", {}).get(service) if not new_owner else None
        roster = "staleFollowers" if stale_owner else ("addedOwners" if new_owner else "addedFollowers")
        require(record["engineContainerIDs"].get(service) == cid and service in view.get(roster, []),
                "Can only detach the exact dynamically enrolled service")
        nonce = record.get("incarnations", {}).get(service, record["generation"])
        if nonce == record["generation"]:
            boot = load(path / "config.json")
            require(stale_owner and boot["engineContainerIDs"].get(service) == cid, "Boot follower identity changed")
            member = next(m for m in boot["members"] if m["name"] == service)
        else:
            member = staged_member(path, record, nonce)
            require(member["engineID"] == cid, "Staged member identity changed")
        owner = member["namespaceOwner"]
        require(((owner == service) if new_owner else
                (owner != service and (stale_owner or record["engineContainerIDs"].get(owner)) == args.owner_engine_id)) and
                view["members"][service].get("incarnation") == nonce and
                view["members"][service]["state"] in ("created", "exited"), "Stop the added service before removal")
        if new_owner:
            require(all(m["namespaceOwner"] != service for m in remaining_members(path, record, service)),
                    "Remove the enrolled owner's namespace followers before removing its VM")
        journal = {"operation": "remove", "service": service, "engineID": cid, "owner": owner,
                   "generation": args.generation, "expected": nonce, "incarnation": nonce, **identity}
        if stale_owner:
            journal["currentOwnerID"] = record["engineContainerIDs"][owner]
            require(journal["currentOwnerID"] != stale_owner, "Stale follower still has its original owner")
        enrollment_receipt(state, journal)
        record["pendingFollower"] = journal
        save(state / "state.json", record)
        fcntl.flock(lock, fcntl.LOCK_SH)
        view = reconcile(state, path, record)
        fcntl.flock(lock, fcntl.LOCK_EX)
        collect_retired(state, path, record, view)
        return status(state, record, view)


def replace(args, spec, new_owner=False):
    state, service = args.state_dir, name(args.service)
    previous, new = args.previous_engine_id, args.engine_id
    require(spec.get("id") == state.name and spec.get("engineContainerIDs", {}).get(service, {}).get("pinned") is True,
            "Member replacement requires its Engine image pin")
    with cache_lock(state, shared=True) as base:
        require(base is not None, "Missing Docker container image pin cache")
        config, init, roots, pins, fingerprint = resolve(running_engine_resources(spec, state), args.store.resolve(strict=True), base)
        with project_lock(state) as lock:
            record, path = locked_generation(state, args.generation if new_owner else None)
            validate_update(record, config, service, previous, new, new_owner)
            view = contact(path, {"op": "status"})
            expected = record.get("incarnations", {}).get(service, record["generation"])
            require(view["members"][service]["incarnation"] == expected, "Supervisor member identity changed")
            if not new_owner and record["engineTopology"]["followers"][service] != config["engineTopology"]["followers"][service]:
                provider = next(m["namespaceOwner"] for m in config["members"] if m["name"] == service)
                require(provider in view.get("liveBindOwners", []), "The running supervisor cannot change this follower's mounts")
            if record["engineContainerIDs"][service] == new:
                require(record["fingerprint"] == fingerprint and staged_member(path, record, expected)["previousEngineID"] == previous
                        and (not new_owner or service in view.get("addedOwners", [])),
                        "Replacement identity or configuration changed after commit")
                return status(state, record, view)
            if not new_owner:
                require(service in view.get("replaceableFollowers", []), "Supervisor cannot replace this service in the current generation")
            definition = digest(next(m for m in spec["members"] if m["name"] == service))
            receipt = check_receipts(state, service, previous, new, definition, record["generation"] if new_owner else None)
            require(view["members"][service]["state"] in ("created", "exited"), "Stop the old service before replacement")
            member = next(m for m in config["members"] if m["name"] == service)
            candidate = dict(member, previousEngineID=previous)
            journal = {"service": service, "expected": expected, "incarnation": secrets.token_hex(12), "previousID": previous,
                       "engineID": new, "images": pins, "definition": definition, "fingerprint": fingerprint,
                       "topology": config["engineTopology"]}
            if new_owner:
                require(member["namespaceOwner"] == service, "Replacement must own its network namespace")
                journal.update(kind="owner", generation=record["generation"])
                follower_ids = {m["name"]: record["engineContainerIDs"][m["name"]] for m in config["members"]
                                if m["namespaceOwner"] == service and m["name"] != service}
                followers = stopped_followers(state, path, record, view, service, new, follower_ids)
                if followers:
                    definitions = {m["name"]: digest(m) for m in spec["members"]}
                    require(all(pin["definition"] == definitions[key] for key, pin in followers.items()),
                            "Enrolled follower create definition changed")
                    journal["followers"] = followers
                    # These block devices are attached at VM boot, even if their follower is later removed.
                    candidate["followerVolumeBackings"] = {p: identity for pin in followers.values()
                                                          for p, identity in pin["volumes"].items()}
                    candidate["mounts"] = []
                    for mount in member["mounts"]:
                        if mount["kind"] == "directory":
                            identity = mount.get("externalDirectory") or config["engineTopology"]["binds"][mount["source"]]
                            mount = dict(mount, directoryIdentity=identity)
                        candidate["mounts"].append(mount)
            else:
                original = (staged_member(path, record, expected) if expected != record["generation"] else
                            next(m for m in load(path / "config.json")["members"] if m["name"] == service))
                candidate["mounts"] = replacement_mounts(state, path, args.store.resolve(strict=True), record, config,
                                                         original, member, view, receipt)
                journal.update(liveBindIdentities=receipt.get("liveBindIdentities", {}), liveBindGeneration=record["generation"])
                if service in record.get("staleFollowerOwners", {}):
                    owner = member["namespaceOwner"]
                    journal.update(boundOwnerID=record["engineContainerIDs"][owner], generation=record["generation"],
                                   expectedOwnerIncarnation=record.get("incarnations", {}).get(owner, record["generation"]))
            collect_retired(state, path, record, view)
            # Retain action.lock across the transaction while unrelated live inventory and exec continue to use project.lock.
            fcntl.flock(lock, fcntl.LOCK_SH)
            stage(state, path, record, candidate, roots[service], journal, init=init if new_owner else None)
            view = reconcile(state, path, record)
            fcntl.flock(lock, fcntl.LOCK_EX)
            collect_retired(state, path, record, view)
            return status(state, record, view)

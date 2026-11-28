"""Stage a verified image and reconcile the supervisor's live provider identity."""
import os
from pathlib import Path
import re
import secrets
import shutil

from host import SupervisorRejected, clone, contact, identify, load, private_dir, private_file, require, save
from packaged_assets import runtime_binary


def prepare_manager(path, config, init, owners=None):
    tools = path / "manager-bin"
    tools.mkdir(mode=0o700)
    binary = tools / "loop-manager"
    shutil.copyfile(runtime_binary("loop-manager"), binary)
    binary.chmod(0o500)
    stage = path / "replacements"
    stage.mkdir(mode=0o700)
    config.update(liveReplacement=True, managerBinary=str(binary), replacementDir=str(stage))
    if owners is None:
        root = path / "manager.ext4"
        clone(init, root)
        config["managerRoot"] = str(root)
    else:
        config["projectManagerRoots"] = {}
        for index, owner in enumerate(owners):
            root = path / f"manager-{index}.ext4"
            clone(init, root)
            config["projectManagerRoots"][owner] = str(root)


def files(path, nonce):
    require(isinstance(nonce, str) and re.fullmatch(r"[0-9a-f]{24}", nonce), "Invalid provider incarnation")
    return private_dir(path / "replacements") / (nonce + ".ext4"), path / ("replace-" + nonce + ".json")


def owner_disks(path, nonce):
    require(isinstance(nonce, str) and re.fullmatch(r"[0-9a-f]{24}", nonce), "Invalid owner incarnation")
    return {kind: path / f"owner-{kind}-{nonce}.ext4" for kind in ("init", "dns", "manager")}


def staged_member(path, record, nonce):
    disk, descriptor = files(path, nonce)
    ids = record["staged"][nonce]
    private_file(disk)
    require(identify(disk) == ids["disk"] and identify(descriptor) == ids["descriptor"],
            "Provider disk or configuration identity changed")
    if "ownerDisks" in ids:
        for kind, file in owner_disks(path, nonce).items():
            private_file(file)
            require(identify(file) == ids["ownerDisks"][kind], "Staged owner support disk identity changed")
    member = load(descriptor)
    require(member["rootfs"] == str(disk), "Provider configuration references the wrong root disk")
    return member


def collect_retired(state, path, record, view):
    retained = view.get("retainedIncarnations")
    if not isinstance(retained, list) or any(m["state"] == "replacing" for m in view["members"].values()):
        return
    keep = set(retained) | set(record.get("incarnations", {}).values())
    if record.get("pending"):
        keep.add(record["pending"]["incarnation"])
    if record.get("pendingFollower"):
        keep.add(record["pendingFollower"]["incarnation"])
    for nonce in list(record.get("staged", {})):
        if nonce in keep:
            continue
        ids = record["staged"][nonce]
        retired = dict(zip(files(path, nonce), (ids["disk"], ids["descriptor"])))
        if "ownerDisks" in ids:
            retired.update({file: ids["ownerDisks"][kind] for kind, file in owner_disks(path, nonce).items()})
        for file, identity in retired.items():
            if os.path.lexists(file):
                private_file(file)
                require(identify(file) == identity, "Retired provider file identity changed")
                file.unlink()
        del record["staged"][nonce]
        save(state / "state.json", record)


def reconcile(state, path, record):
    pending = record.get("pending")
    if not pending:
        return
    view = contact(path, {"op": "status"})
    provider = pending["provider"]
    actual = view["members"][provider].get("incarnation")
    if actual == pending["incarnation"]:
        staged_member(path, record, actual)
        record.setdefault("incarnations", {})[provider] = actual
        record.update(fingerprint=pending["fingerprint"], images=pending["images"])
        del record["pending"]
        save(state / "state.json", record)
    else:
        require(actual == pending["expected"], "Supervisor reported an unknown provider incarnation")
    collect_retired(state, path, record, view)


def replace(state, path, record, config, roots, pins, fingerprint):
    require(record["replacementTopology"] == config["replacementTopology"],
            "Updating the editor, mounts, kernel or VM resources requires pod down before up")
    provider = config["members"][0]
    service = provider["name"]
    expected = record.get("incarnations", {}).get(service, record["generation"])
    pending = record.get("pending")
    if pending:
        require(pending["fingerprint"] == fingerprint, "Retry the pending provider configuration or run pod down")
        nonce = pending["incarnation"]
        member = staged_member(path, record, nonce)
    else:
        nonce = secrets.token_hex(12)
        disk, descriptor = files(path, nonce)
        require(not os.path.lexists(disk) and not os.path.lexists(descriptor), "Provider staging path is occupied")
        initial = load(path / "config.json")["members"][0]
        member = dict(provider, rootfs=str(disk), mounts=initial["mounts"])
        clone(roots[service], disk)
        save(descriptor, member)
        record.setdefault("staged", {})[nonce] = {"disk": identify(disk), "descriptor": identify(descriptor)}
        record["pending"] = {"incarnation": nonce, "expected": expected, "provider": service,
                             "fingerprint": fingerprint, "images": pins}
        save(state / "state.json", record)
    try:
        contact(path, {"op": "replace", "member": service, "expectedIncarnation": expected,
                       "incarnation": nonce, "replacement": member}, timeout=180)
    except SupervisorRejected:
        # An explicit rejection may have restored the original process. A transport
        # interruption leaves the journal intact for a retry against authoritative status.
        view = contact(path, {"op": "status"})
        prior = view["members"][service]
        if prior.get("incarnation") == expected and prior["state"] == "running" and (
                isinstance(view.get("retainedIncarnations"), list) and nonce not in view["retainedIncarnations"]):
            del record["pending"]
            save(state / "state.json", record)
            collect_retired(state, path, record, view)
        raise
    reconcile(state, path, record)
    require(record["fingerprint"] == fingerprint and "pending" not in record, "Provider update is still in progress")

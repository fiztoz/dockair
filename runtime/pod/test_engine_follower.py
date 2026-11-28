"""Exercise Engine identity handoff across lost replies, retries, and stale lifecycle requests."""
from contextlib import ExitStack, nullcontext
from copy import deepcopy
from pathlib import Path
from types import SimpleNamespace
import tempfile
import unittest
from unittest.mock import patch

import engine_follower as follower
import host
import pod_inventory


class EngineFollowerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.state = self.home / "pods/demo"
        self.state.mkdir(mode=0o700, parents=True)
        self.path = self.home / "generation"
        self.path.mkdir(mode=0o700)
        (self.path / "replacements").mkdir(mode=0o700)
        self.gen, self.old, self.new, self.owner = "a" * 24, "1" * 64, "2" * 64, "3" * 64
        self.incarnation, self.phase, self.failure = self.gen, "exited", None
        self.live_bind_owners = []
        self.invocations = []
        block = {"kind": "ext4", "source": "data", "destination": "/data", "readOnly": False, "noCopy": False}
        self.members = [{"name": k, "namespaceOwner": "db", "command": [k], "mounts": [] if k == "db" else [block]}
                        for k in ("db", "editor")]
        self.config = {"id": "demo", "projectNetworks": ["demo_net"], "members": self.members,
                       "engineContainerIDs": {"db": self.owner, "editor": self.old}}
        self.pins = {"init": "init", "service:db": "dbimage", "service:editor": "previous"}
        shape = follower.topology(self.config, self.pins, [], [0, 1])
        self.record = {"directory": str(self.path), "generation": self.gen, "fingerprint": "old", "images": self.pins,
                       "engineTopology": shape, "engineContainerIDs": dict(self.config["engineContainerIDs"])}
        self.boot = deepcopy(self.config)
        self.boot["members"][1]["mounts"][0]["source"] = str(self.state / "volumes/data.ext4")
        host.save(self.path / "config.json", dict(self.boot, memoryMiB=1024))
        host.save(self.state / "owner.json", {"id": "demo", "schema": 1})
        host.save(self.state / "state.json", self.record)
        self.config["engineContainerIDs"]["editor"] = self.new
        self.config["members"][1]["command"] = ["next-editor"]
        self.pins = dict(self.pins, **{"service:editor": "next"})
        self.rows = {self.old: {"id": self.old, "service": "editor", "project": "demo", "removed": True},
                     self.new: {"id": self.new, "service": "editor", "project": "demo", "replaces": self.old,
                                "pinned": True, "member": self.members[1]}}
        self.save_receipts()
        self.spec = {"id": "demo", "engineContainerIDs": {"editor": {"id": self.new, "pinned": True}}, "members": self.members}
        self.args = SimpleNamespace(state_dir=self.state, store=self.home, service="editor",
                                    previous_engine_id=self.old, engine_id=self.new)
        stack = ExitStack()
        self.addCleanup(stack.close)
        stack.enter_context(patch.object(follower, "cache_lock", return_value=nullcontext(self.home)))
        stack.enter_context(patch.object(follower, "resolve", side_effect=self.resolve))
        stack.enter_context(patch.object(follower, "clone", side_effect=self.clone))
        for module in (follower, host, pod_inventory):
            stack.enter_context(patch.object(module, "generation", return_value=self.path))
            stack.enter_context(patch.object(module, "contact", side_effect=self.contact))
        for module in (follower, host):
            stack.enter_context(patch.object(module, "take_lease", return_value=None))

    def save_receipts(self):
        host.save(self.home / "state.json", {"EnginePodContainers": self.rows})

    def resolve(self, spec, store, base):
        cfg = deepcopy(self.config)
        binds = [(m["source"], host.identify(Path(m["source"]))) for s in cfg["members"]
                 for m in s["mounts"] if m["kind"] == "directory"]
        cfg["engineTopology"] = follower.topology(cfg, self.pins, binds, [0, 1])
        return cfg, self.home, {"editor": self.home}, self.pins, "next-" + self.args.engine_id

    def clone(self, source, disk):
        disk.write_bytes(b"new private disk")
        disk.chmod(0o600)

    def contact(self, path, message, timeout=0):
        if message["op"] == "replace-follower":
            self.invocations.append(message)
            self.assertEqual(message["expectedIncarnation"], self.incarnation)
            self.assertEqual(message["replacement"]["mounts"][:1], self.boot["members"][1]["mounts"][:1])
            if self.failure == "reject":
                raise host.SupervisorRejected("candidate rejected")
            if self.failure == "before":
                raise ConnectionResetError()
            self.incarnation, self.phase = message["incarnation"], "created"
            if self.failure == "after":
                raise ConnectionResetError()
        return {"deferMemberStart": True, "retainedIncarnations": [], "replaceableFollowers": ["editor"],
                "liveBindOwners": self.live_bind_owners,
                "members": {"db": {"incarnation": self.gen, "state": "running"},
                            "editor": {"incarnation": self.incarnation, "state": self.phase}},
                "endpoints": {"db": [], "editor": []}, "publishedPorts": {}}

    def replace(self):
        return follower.replace(self.args, self.spec)

    def status(self, cid):
        return host.control(SimpleNamespace(state_dir=self.state, action="status", service="editor", engine_id=cid))

    def test_lost_reply_publishes_live_inventory_and_status_recovers_exact_id(self):
        self.failure = "after"
        with self.assertRaises(ConnectionResetError):
            self.replace()
        record = host.load(self.state / "state.json")
        self.assertIn("pendingFollower", record)
        by_name = {r["service"]: r for r in pod_inventory.member_rows(self.state, record, False)}
        self.assertEqual(by_name["editor"]["id"], self.new)
        self.assertEqual(by_name["editor"]["networkMode"], "container:" + self.owner)
        self.assertEqual(by_name["db"]["generation"], self.gen)
        with self.assertRaisesRegex(ValueError, "identity changed"):
            self.status(self.old)
        self.assertEqual(self.status(self.new)["members"]["editor"]["state"], "created")
        self.assertEqual(self.replace()["engineContainerIDs"]["editor"], self.new)
        self.assertEqual(len(self.invocations), 1)

    def test_lost_request_replays_the_same_nonce_and_successor_can_be_replaced(self):
        self.failure = "before"
        with self.assertRaises(ConnectionResetError):
            self.replace()
        self.failure = None
        self.status(self.new)
        self.assertEqual(self.invocations[0], self.invocations[1])
        self.phase = "exited"
        next_id = "4" * 64
        self.rows[self.new]["removed"] = True
        self.rows[next_id] = dict(self.rows[self.new], id=next_id, replaces=self.new, removed=False)
        self.save_receipts()
        self.config["engineContainerIDs"]["editor"] = next_id
        self.spec["engineContainerIDs"]["editor"]["id"] = next_id
        self.args.previous_engine_id, self.args.engine_id = self.new, next_id
        self.assertEqual(self.replace()["engineContainerIDs"], {"db": self.owner, "editor": next_id})
        self.assertEqual(self.invocations[-1]["expectedIncarnation"], self.invocations[0]["incarnation"])

    def test_incompatible_mounts_stale_predecessor_and_running_member_are_rejected(self):
        self.members[1]["mounts"][0]["readOnly"] = True
        with self.assertRaisesRegex(ValueError, "mounts"):
            self.replace()
        self.members[1]["mounts"][0]["readOnly"] = False
        self.phase = "running"
        with self.assertRaisesRegex(ValueError, "Stop the old"):
            self.replace()
        self.phase = "exited"
        self.args.previous_engine_id = "5" * 64
        with self.assertRaisesRegex(ValueError, "identity changed"):
            self.replace()
        self.assertFalse(self.invocations)

    def extra_editor_mount(self, read_only=True):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        source = Path(temp.name).resolve() / "extra"
        source.mkdir()
        mount = {"source": str(source), "kind": "directory", "destination": "/extra", "readOnly": read_only}
        self.members[1]["mounts"].append(mount)
        self.rows[self.new].update(liveBindIdentities={"/extra": host.identify(source)}, liveBindGeneration=self.gen)
        self.live_bind_owners = ["db"]
        self.save_receipts()
        return source

    def test_additive_rebuild_pins_directory_across_lost_reply_and_next_rebuild(self):
        source = self.extra_editor_mount()
        self.failure = "after"
        with self.assertRaises(ConnectionResetError):
            self.replace()
        mounts = self.invocations[0]["replacement"]["mounts"]
        self.assertEqual(mounts[0], self.boot["members"][1]["mounts"][0])
        self.assertEqual(mounts[1], {"kind": "directory", "source": str(source), "destination": "/extra",
                                    "readOnly": True, "directoryIdentity": host.identify(source)})
        self.failure = None
        result = self.replace()
        self.assertEqual(result["engineContainerIDs"]["db"], self.owner)
        self.assertEqual(result["liveBindOwners"], ["db"])
        self.assertEqual(len(self.invocations), 1)
        # A new follower cannot reuse a private directory that wasn't present when its owner booted.
        with self.assertRaisesRegex(ValueError, "not enrolled"):
            follower.validate_grants(self.path, {"namespaceOwner": "db", "mounts": [mounts[1]]},
                                     host.load(self.state / "state.json"))
        next_id = "5" * 64
        self.rows[self.new]["removed"] = True
        self.members[1]["command"] = ["next-again"]
        self.rows[next_id] = {"id": next_id, "service": "editor", "project": "demo", "pinned": True,
                              "member": self.members[1], "replaces": self.new}
        self.save_receipts()
        self.config["engineContainerIDs"]["editor"] = self.spec["engineContainerIDs"]["editor"]["id"] = next_id
        self.args.previous_engine_id, self.args.engine_id = self.new, next_id
        self.phase = "exited"
        self.replace()
        self.assertEqual(self.invocations[-1]["replacement"]["mounts"], mounts)

    def test_rebuild_requires_exact_create_grant_directory_generation_and_safe_target(self):
        source = self.extra_editor_mount()
        self.live_bind_owners = []
        with self.assertRaisesRegex(ValueError, "supervisor cannot change"):
            self.replace()
        self.live_bind_owners = ["db"]
        self.rows[self.new]["liveBindGeneration"] = "d" * 24
        self.save_receipts()
        with self.assertRaisesRegex(ValueError, "another VM"):
            self.replace()
        self.rows[self.new]["liveBindGeneration"] = self.gen
        self.save_receipts()
        source.rename(source.with_name("first"))
        source.mkdir()
        with self.assertRaisesRegex(ValueError, "changed since Docker create"):
            self.replace()
        self.members[1]["mounts"][-1]["destination"] = "/dev/extra"
        self.rows[self.new]["liveBindIdentities"] = {"/dev/extra": host.identify(source)}
        self.save_receipts()
        with self.assertRaisesRegex(ValueError, "non-device"):
            self.replace()
        self.members[1]["mounts"][-1].update(source=str(self.state), destination="/extra")
        self.rows[self.new]["liveBindIdentities"] = {"/extra": host.identify(self.state)}
        self.save_receipts()
        with self.assertRaisesRegex(ValueError, "private gateway"):
            self.replace()
        self.assertFalse(self.invocations)

    def test_interrupted_directory_addition_does_not_use_retargeted_path_on_retry(self):
        source = self.extra_editor_mount()
        self.failure = "before"
        with self.assertRaises(ConnectionResetError):
            self.replace()
        source.rename(source.with_name("original"))
        source.mkdir()
        self.failure = None
        with self.assertRaisesRegex(ValueError, "directory was replaced"):
            self.status(self.new)
        self.assertEqual(len(self.invocations), 1)
        # Restoring the authorized directory allows the same nonce to finish.
        source.rmdir()
        source.with_name("original").rename(source)
        self.assertEqual(self.status(self.new)["engineContainerIDs"]["editor"], self.new)
        self.assertEqual(self.invocations[0], self.invocations[1])

    def test_new_writable_alias_cannot_cover_an_existing_readonly_bind(self):
        parent = self.extra_editor_mount()
        self.replace()
        original = host.load(self.state / "state.json")
        new_id = "5" * 64
        self.rows[self.new]["removed"] = True
        child = parent / "child"
        child.mkdir()
        self.members[1]["mounts"].append({"source": str(child), "kind": "directory", "destination": "/rw", "readOnly": False})
        self.rows[new_id] = {"id": new_id, "service": "editor", "project": "demo", "pinned": True, "member": self.members[1],
                             "replaces": self.new, "liveBindGeneration": self.gen, "liveBindIdentities": {"/rw": host.identify(child)}}
        self.save_receipts()
        self.config["engineContainerIDs"]["editor"] = self.spec["engineContainerIDs"]["editor"]["id"] = new_id
        self.args.previous_engine_id, self.args.engine_id = self.new, new_id
        self.phase = "exited"
        with self.assertRaisesRegex(ValueError, "read-only share"):
            self.replace()
        self.assertEqual(host.load(self.state / "state.json"), original)
        self.assertEqual(len(self.invocations), 1)

    def test_definite_rejection_preserves_old_identity_and_retry_stages_fresh(self):
        self.failure = "reject"
        with self.assertRaisesRegex(host.SupervisorRejected, "candidate rejected"):
            self.replace()
        self.assertNotIn("pendingFollower", host.load(self.state / "state.json"))
        self.assertEqual(self.status(self.old)["engineContainerIDs"]["editor"], self.old)
        self.failure = None
        self.replace()
        self.assertNotEqual(self.invocations[0]["incarnation"], self.invocations[1]["incarnation"])
        self.assertFalse(Path(self.invocations[0]["replacement"]["rootfs"]).exists())

    def test_interrupted_preparation_is_reclaimed_before_a_new_stage(self):
        abandoned = "b" * 24
        disk, _ = follower.files(self.path, abandoned)
        self.clone(None, disk)
        host.save(self.state / "state.json", dict(self.record, preparingFollower=abandoned))
        self.replace()
        self.assertFalse(disk.exists())
        self.assertNotIn("preparingFollower", host.load(self.state / "state.json"))

    def test_reserved_mount_on_owner_preserves_ordinary_cold_plan(self):
        members = deepcopy(self.members)
        self.assertEqual(follower.eligible_owners(members), {"db"})
        members[0]["mounts"].append({"destination": "/sys/fs"})
        self.assertEqual(follower.eligible_owners(members), set())
        members.append({"name": "other", "namespaceOwner": "other", "mounts": []})
        self.assertEqual(follower.eligible_owners(members), {"other"})

    def test_lifecycle_controls_pin_the_replacement_incarnation(self):
        self.replace()
        args = SimpleNamespace(action="stop-member", state_dir=self.state, service="editor",
                               signal=None, timeout=3, engine_id=self.old)
        with patch.object(host, "contact", return_value={"ok": True}) as rpc:
            with self.assertRaisesRegex(ValueError, "identity changed"):
                host.control(args)
            rpc.assert_not_called()
            args.engine_id = self.new
            for action in ("start-member", "stop-member"):
                args.action = action
                host.control(args)
                self.assertEqual(rpc.call_args.args[1]["expectedIncarnation"], self.incarnation)

    def test_live_enrollment_preserves_the_running_vm_allocation(self):
        self.assertEqual(host.running_engine_resources(self.spec, self.state)["memoryMiB"], 1024)
        self.assertNotIn("memoryMiB", self.spec)
        explicit = dict(self.spec, memoryMiB=1536)
        self.assertIs(host.running_engine_resources(explicit, self.state), explicit)

    def prepare_add(self, independent=False):
        self.config = deepcopy(self.boot)
        self.config["members"] = deepcopy(self.members)
        self.config["members"][1]["command"] = ["editor"]
        self.config["engineContainerIDs"] = {"db": self.owner, "editor": self.old, "client": self.new}
        self.config["members"].append({"name": "client", "namespaceOwner": "db", "mounts": [], "command": ["client"],
                                       "environment": [], "user": "", "workingDir": "/"})
        if independent:
            self.config["members"][-1].update(namespaceOwner="client", networkAttachments=[{"name": "demo_net", "aliases": ["tool"]}])
            self.config["engineNetworkIDs"] = {"demo_net": "9" * 64}
            self.config["projectNetworkKeys"] = {"demo_net": "net"}
            self.boot.update(engineNetworkIDs=self.config["engineNetworkIDs"], projectNetworkKeys=self.config["projectNetworkKeys"])
            host.save(self.path / "config.json", dict(self.boot, memoryMiB=1024))
            self.record["engineTopology"]["scope"] = follower.topology(self.config, dict(self.record["images"],
                **{"service:client": "clientimage"}), [], [0, 1])["scope"]
            host.save(self.state / "state.json", self.record)
        self.pins = dict(self.record["images"], **{"service:client": "clientimage"})
        self.spec = {"id": "demo", "members": self.config["members"],
                     "engineContainerIDs": {"client": {"id": self.new, "pinned": True}}}
        self.args.service, self.args.generation, self.args.owner_engine_id = "client", self.gen, self.owner
        self.rows[self.owner] = {"id": self.owner, "service": "db", "project": "demo"}
        self.rows[self.new] = {"id": self.new, "service": "client", "project": "demo", "pinned": True,
                               "member": self.spec["members"][2],
                               "enrollment": {"generation": self.gen, **({"kind": "owner"} if independent else {"ownerID": self.owner})}}
        self.save_receipts()
        self.live = {"db": {"state": "running", "incarnation": self.gen},
                     "editor": {"state": "running", "incarnation": self.gen}}
        self.ops = []
        self.fail_when = None
        self.retained = []
        self.group = []
        self.stale = set()
        self.rebound = set()
        def membership_call(_path, message, timeout=0):
            op, key = message["op"], message.get("member")
            if op in ("add-follower", "replace-follower", "remove-follower", "add-owner", "replace-owner", "remove-owner"):
                self.ops.append(deepcopy(message))
                if self.fail_when == "reject":
                    raise host.SupervisorRejected("rejected candidate")
                if self.fail_when == "before":
                    raise ConnectionResetError()
                if op in ("add-follower", "add-owner"):
                    self.assertEqual(message["expectedIncarnation"], self.gen)
                    self.live[key] = {"state": "created", "incarnation": message["incarnation"]}
                elif op in ("replace-follower", "replace-owner"):
                    self.assertEqual(message["expectedIncarnation"], self.live[key]["incarnation"])
                    if op == "replace-owner" and self.group:
                        self.assertEqual(message["expectedFollowers"], {s: self.live[s]["incarnation"] for s in self.group})
                    if self.fail_when == "during":
                        self.live[key]["state"] = "replacing"
                        self.retained = [message["incarnation"]]
                        raise ConnectionResetError()
                    self.live[key] = {"state": "created", "incarnation": message["incarnation"]}
                    if op == "replace-owner":
                        self.stale.update(self.group)
                    else:
                        if key in self.stale:
                            self.rebound.add(key)
                        self.stale.discard(key)
                    self.retained = []
                else:
                    self.assertEqual(message["expectedIncarnation"], self.live[key]["incarnation"])
                    del self.live[key]
                    self.stale.discard(key)
                    self.rebound.discard(key)
                    if key in self.group:
                        self.group.remove(key)
                if self.fail_when == "after":
                    raise ConnectionResetError()
            added = ["client"] if "client" in self.live and self.live["client"]["incarnation"] != self.gen else []
            endpoints = {name: [] for name in self.live}
            if independent and added:
                endpoints["client"] = [{"name": "demo_net", "address": "192.0.2.2", "prefixLength": 24}]
            return {"deferMemberStart": True, "members": deepcopy(self.live), "enrollableOwners": ["db"],
                    "replaceableOwners": ["client"] if independent and "client" in self.live and not self.group else [],
                    "replaceableOwnerGroups": {"client": list(self.group)} if self.group else {},
                    "staleFollowers": sorted(self.stale),
                    "replaceableFollowers": ["editor"] + (["client"] if "client" in self.live else []),
                    "addedFollowers": (sorted(self.rebound) + (["sidecar"] if "sidecar" in self.live else [])) if independent else added,
                    "addedOwners": added if independent else [],
                    "supportsOwnerEnrollment": independent, "retainedIncarnations": self.retained,
                    "endpoints": endpoints, "publishedPorts": {}}
        stack = ExitStack()
        self.addCleanup(stack.close)
        for module in (follower, host, pod_inventory):
            stack.enter_context(patch.object(module, "contact", side_effect=membership_call))
        def resolve(spec, store, base):
            cfg = deepcopy(self.config)
            binds = [(m["source"], host.identify(Path(m["source"]))) for s in cfg["members"]
                     for m in s["mounts"] if m["kind"] == "directory"]
            cfg["engineTopology"] = follower.topology(cfg, self.pins, binds, [0, 1])
            cfg["members"][-1]["docker"] = {"imageID": "clientimage"}
            return cfg, self.home, {m["name"]: self.home for m in cfg["members"]}, self.pins, "fingerprint-" + self.args.engine_id
        stack.enter_context(patch.object(follower, "resolve", side_effect=resolve))

    def prepare_owner_replacement(self, cold):
        self.prepare_add(independent=True)
        # db and editor stay on net. The client's original VM is the only VM on tools.
        self.config["projectNetworks"] = ["demo_net", "demo_tools"]
        self.config["engineNetworkIDs"]["demo_tools"] = "7" * 64
        self.config["projectNetworkKeys"]["demo_tools"] = "tools"
        client = self.config["members"][-1]
        client["networkAttachments"] = [{"name": "demo_tools", "aliases": ["old-tool"]}]
        self.config["members"][0]["networkAttachments"] = [{"name": "demo_net", "aliases": []}]
        self.boot["members"][0]["networkAttachments"] = self.config["members"][0]["networkAttachments"]
        self.boot["projectNetworks"] = list(self.config["projectNetworks"])
        self.old_volume = self.state / "volumes" / "old.ext4"
        self.old_volume.parent.mkdir(mode=0o700)
        self.clone(None, self.old_volume)
        host.save(self.state / "volumes.json", {"old": {"stage": ".new-" + "b" * 24, "inode": host.identify(self.old_volume)}})
        client["mounts"] = [{"kind": "ext4", "destination": "/old", "source": "old", "noCopy": True, "readOnly": False}]
        initial = deepcopy(self.config)
        if cold:
            self.boot["members"].append(deepcopy(client))
            self.boot["members"][-1]["mounts"][0]["source"] = str(self.old_volume)
            self.boot["engineContainerIDs"]["client"] = self.new
            self.live["client"] = {"state": "exited", "incarnation": self.gen}
            self.record["images"] = self.pins
        else:
            initial["members"].pop()
            del initial["engineContainerIDs"]["client"]
        self.record["engineTopology"] = follower.topology(initial, self.pins, [], [0, 1])
        self.record["engineContainerIDs"] = dict(initial["engineContainerIDs"])
        host.save(self.path / "config.json", dict(self.boot, memoryMiB=1024))
        host.save(self.state / "state.json", self.record)
        self.save_receipts()
        if not cold:
            follower.add(self.args, self.spec, new_owner=True)
        self.bind = self.home / "client-files"
        self.bind.mkdir()
        self.next_id = "8" * 64
        client.update(command=["updated"], networkAttachments=[{"name": "demo_net", "aliases": ["new-tool"]}],
                      ports=[{"target": 80, "published": 0, "protocol": "tcp", "hostIP": "127.0.0.1"}],
                      mounts=[{"kind": "directory", "source": str(self.bind), "destination": "/files", "readOnly": True}])
        self.pins = dict(self.pins, **{"service:client": "updated-image"})
        self.rows[self.new]["removed"] = True
        self.rows[self.next_id] = {"id": self.next_id, "service": "client", "project": "demo", "pinned": True,
                                   "member": client, "replaces": self.new, "enrollment": {"kind": "owner", "generation": self.gen}}
        self.save_receipts()
        self.config["engineContainerIDs"]["client"] = self.spec["engineContainerIDs"]["client"]["id"] = self.next_id
        self.args.previous_engine_id, self.args.engine_id = self.new, self.next_id

    def test_replacing_boot_owner_replays_half_detached_transaction_and_releases_old_volume(self):
        self.prepare_owner_replacement(cold=True)
        self.fail_when = "during"
        with self.assertRaises(ConnectionResetError):
            follower.replace(self.args, self.spec, new_owner=True)
        in_flight = host.load(self.state / "state.json")
        rows = {r["service"]: r for r in pod_inventory.member_rows(self.state, in_flight, False)}
        self.assertEqual((rows["client"]["id"], rows["client"]["state"]), (self.new, "restarting"))
        self.assertEqual(rows["editor"]["networkMode"], "container:" + self.owner)
        with self.assertRaisesRegex(ValueError, "attached"):
            host.require_detached_volume(self.state, in_flight, "old")
        self.args.generation = "9" * 24
        with self.assertRaisesRegex(ValueError, "generation identity changed"):
            follower.replace(self.args, self.spec, new_owner=True)
        self.assertEqual(len(self.ops), 1)
        self.args.generation = self.gen
        self.fail_when = "after"
        with self.assertRaises(ConnectionResetError):
            follower.replace(self.args, self.spec, new_owner=True)
        self.assertEqual(self.ops[0], self.ops[1])
        candidate = self.ops[0]["replacement"]
        self.assertEqual(candidate["previousEngineID"], self.new)
        self.assertEqual(candidate["networkAttachments"], [{"name": "demo_net", "aliases": ["new-tool"]}])
        self.assertEqual(candidate["ports"][0]["target"], 80)
        self.assertEqual(candidate["mounts"][0]["source"], str(self.bind))
        rows = {r["service"]: r for r in pod_inventory.member_rows(self.state, in_flight, False)}
        self.assertEqual((rows["client"]["id"], rows["client"]["networkMode"]), (self.next_id, "demo_net"))
        self.assertEqual(rows["db"]["id"], self.owner)
        self.assertEqual(rows["editor"]["generation"], self.gen)
        self.fail_when = None
        result = follower.replace(self.args, self.spec, new_owner=True)
        self.assertEqual(result["replaceableOwners"], ["client"])
        self.assertEqual(result["projectNetworkKeys"], {"demo_net": "net", "demo_tools": "tools"})
        self.assertEqual(result["engineNetworkIDs"]["demo_tools"], "7" * 64)
        record = host.load(self.state / "state.json")
        host.require_detached_volume(self.state, record, "old")
        self.assertTrue(self.old_volume.exists())
        follower.validate_grants(self.path, {"namespaceOwner": "client", "mounts": candidate["mounts"]}, record)
        self.rows[self.next_id]["removingFollower"] = True
        self.save_receipts()
        self.fail_when = "after"
        with self.assertRaises(ConnectionResetError):
            follower.remove(self.args, new_owner=True)
        rows = pod_inventory.member_rows(self.state, host.load(self.state / "state.json"), False)
        self.assertEqual({r["id"] for r in rows}, {self.old, self.owner})
        self.fail_when = None
        result = follower.remove(self.args, new_owner=True)
        self.assertEqual(set(result["members"]), {"db", "editor"})

    def test_replace_enrolled_owner_preserves_old_disks_until_commit_and_checks_candidate_receipt(self):
        self.prepare_owner_replacement(cold=False)
        old_nonce = self.ops[0]["incarnation"]
        old_files = [*follower.files(self.path, old_nonce), *follower.owner_disks(self.path, old_nonce).values()]
        self.rows[self.next_id]["enrollment"]["generation"] = "9" * 24
        self.save_receipts()
        with self.assertRaisesRegex(ValueError, "enrollment identity changed"):
            follower.replace(self.args, self.spec, new_owner=True)
        self.rows[self.next_id]["enrollment"]["generation"] = self.gen
        self.save_receipts()
        self.fail_when = "before"
        with self.assertRaises(ConnectionResetError):
            follower.replace(self.args, self.spec, new_owner=True)
        self.assertEqual(self.ops[-1]["expectedIncarnation"], old_nonce)
        self.assertTrue(all(p.exists() for p in old_files))
        new_nonce = self.ops[-1]["incarnation"]
        self.bind.rename(self.home / "original")
        self.bind.mkdir()
        self.fail_when = None
        with self.assertRaisesRegex(ValueError, "directory was replaced"):
            follower.replace(self.args, self.spec, new_owner=True)
        self.bind.rmdir()
        (self.home / "original").rename(self.bind)
        follower.replace(self.args, self.spec, new_owner=True)
        self.assertFalse(any(p.exists() for p in old_files))
        self.assertTrue(all(p.exists() for p in follower.owner_disks(self.path, new_nonce).values()))
        self.assertEqual(self.ops[-1], self.ops[-2])

    def test_owner_replacement_rejects_changed_bystander_bridge_or_reassigned_follower(self):
        self.prepare_owner_replacement(cold=True)
        self.config["members"][0]["command"].append("other")
        with self.assertRaisesRegex(ValueError, "Other enrolled members"):
            follower.replace(self.args, self.spec, new_owner=True)
        self.config["members"][0]["command"].pop()
        self.config["engineNetworkIDs"]["demo_tools"] = "6" * 64
        with self.assertRaisesRegex(ValueError, "requires teardown"):
            follower.replace(self.args, self.spec, new_owner=True)
        self.config["engineNetworkIDs"]["demo_tools"] = "7" * 64
        self.config["members"][1]["namespaceOwner"] = "client"
        with self.assertRaisesRegex(ValueError, "Other enrolled members"):
            follower.replace(self.args, self.spec, new_owner=True)
        self.assertFalse(self.ops)

    def prepare_group(self):
        self.prepare_owner_replacement(cold=True)
        self.group = ["editor", "sidecar"]
        self.sidecar = "4" * 64
        self.sidecar_nonce = "b" * 24
        self.shared_dir = self.home / "workspace"
        self.shared_dir.mkdir()
        bind = {"kind": "directory", "source": str(self.shared_dir), "destination": "/code", "readOnly": True}
        self.editor_root = self.path / "root-1.ext4"
        self.clone(None, self.editor_root)
        self.editor_volume = self.old_volume.with_name("data.ext4")
        self.clone(None, self.editor_volume)
        ledger = host.load(self.state / "volumes.json")
        ledger["data"] = {"stage": ".new-" + "f" * 24, "inode": host.identify(self.editor_volume)}
        host.save(self.state / "volumes.json", ledger)
        editor = self.config["members"][1]
        editor.update(namespaceOwner="client")
        editor["mounts"].append(bind)
        self.boot["members"][1].update(namespaceOwner="client", rootfs=str(self.editor_root))
        self.boot["members"][1]["mounts"].append(bind)
        self.live["editor"]["state"] = "exited"
        self.rows[self.old] = {"id": self.old, "service": "editor", "project": "demo", "member": editor, "pinned": True}
        # One follower started in the boot plan. The other already owns a staged private disk.
        sidecar = {"name": "sidecar", "namespaceOwner": "client", "mounts": [], "command": ["sidecar"]}
        self.config["members"].append(sidecar)
        self.config["engineContainerIDs"]["sidecar"] = self.sidecar
        self.pins["service:sidecar"] = "sideimage"
        self.rows[self.sidecar] = {"id": self.sidecar, "service": "sidecar", "project": "demo", "member": sidecar,
                                   "pinned": True, "enrollment": {"generation": self.gen, "ownerID": self.new}}
        self.live["sidecar"] = {"state": "created", "incarnation": self.sidecar_nonce}
        self.side_root, descriptor = follower.files(self.path, self.sidecar_nonce)
        self.clone(None, self.side_root)
        host.save(descriptor, dict(sidecar, rootfs=str(self.side_root), engineID=self.sidecar))
        record = host.load(self.state / "state.json")
        record["staged"] = {self.sidecar_nonce: {"disk": host.identify(self.side_root), "descriptor": host.identify(descriptor)}}
        record["incarnations"] = {"sidecar": self.sidecar_nonce}
        record["engineContainerIDs"]["sidecar"] = self.sidecar
        record["images"]["service:sidecar"] = "sideimage"
        new_shape = follower.topology(self.config, self.pins, [(str(self.shared_dir), host.identify(self.shared_dir))], [0, 1])
        for key in ("editor", "sidecar"):
            record["engineTopology"]["members"][key] = new_shape["members"][key]
        record["engineTopology"].update(followers=new_shape["followers"], binds=new_shape["binds"])
        self.rows[self.next_id]["ownerFollowers"] = {"editor": self.old, "sidecar": self.sidecar}
        host.save(self.path / "config.json", dict(self.boot, memoryMiB=1024))
        host.save(self.state / "state.json", record)
        self.save_receipts()

    def test_group_cutover_replays_exact_roster_and_retains_each_old_follower_until_recreated_or_deleted(self):
        self.prepare_group()
        bystander = deepcopy(self.live["db"])
        self.editor_root.write_bytes(b"old writable root")
        self.fail_when = "during"
        with self.assertRaises(ConnectionResetError):
            follower.replace(self.args, self.spec, new_owner=True)
        pending = host.load(self.state / "state.json")
        self.assertEqual(self.ops[0]["expectedFollowers"], {"editor": self.gen, "sidecar": self.sidecar_nonce})
        self.assertEqual(set(pending["pendingFollower"]["followers"]), set(self.group))
        self.shared_dir.rename(self.home / "original")
        self.shared_dir.mkdir()
        with self.assertRaisesRegex(ValueError, "directory was replaced"):
            follower.replace(self.args, self.spec, new_owner=True)
        self.shared_dir.rmdir()
        (self.home / "original").rename(self.shared_dir)
        self.fail_when = "after"
        with self.assertRaises(ConnectionResetError):
            follower.replace(self.args, self.spec, new_owner=True)
        self.assertEqual(self.ops, [self.ops[0]] * 2)
        rows = {m["service"]: m for m in pod_inventory.member_rows(self.state, pending, False)}
        self.assertEqual(rows["client"]["id"], self.next_id)
        for service, cid in (("editor", self.old), ("sidecar", self.sidecar)):
            self.assertEqual((rows[service]["id"], rows[service]["networkMode"]), (cid, "container:" + self.new))
        self.fail_when = None
        status = follower.replace(self.args, self.spec, new_owner=True)
        self.assertEqual(status["staleFollowerOwners"], dict.fromkeys(self.group, self.new))
        self.assertEqual(self.editor_root.read_bytes(), b"old writable root")
        self.assertTrue(self.side_root.is_file())
        self.assertEqual(len(self.ops), 2)
        with self.assertRaisesRegex(ValueError, "attached"):
            host.require_detached_volume(self.state, host.load(self.state / "state.json"), "data")
        with self.assertRaisesRegex(ValueError, "Recreate the follower"):
            host.control(SimpleNamespace(state_dir=self.state, action="start-member", service="editor"))
        self.rows[self.sidecar]["removingFollower"] = True
        self.save_receipts()
        self.args.service, self.args.owner_engine_id, self.args.engine_id = "sidecar", self.new, self.sidecar
        self.assertNotIn("sidecar", follower.remove(self.args)["members"])
        self.assertFalse(self.side_root.exists())
        # Create the boot follower's successor against the new Docker owner ID.
        self.config["members"].pop()
        del self.config["engineContainerIDs"]["sidecar"], self.pins["service:sidecar"]
        successor = "6" * 64
        self.rows[self.old]["removed"] = True
        self.rows[successor] = dict(self.rows[self.old], id=successor, removed=False, replaces=self.old,
                                    configuration={"HostConfig": {"NetworkMode": "container:" + self.new}})
        self.save_receipts()
        self.config["engineContainerIDs"]["editor"] = successor
        self.spec["engineContainerIDs"]["editor"] = {"id": successor, "pinned": True}
        self.args.service, self.args.previous_engine_id, self.args.engine_id = "editor", self.old, successor
        with self.assertRaisesRegex(ValueError, "Recreate the follower"):
            follower.replace(self.args, self.spec)
        self.rows[successor]["configuration"]["HostConfig"]["NetworkMode"] = "container:" + self.next_id
        self.rows[successor]["enrollment"] = {"ownerID": self.next_id, "generation": self.gen}
        self.save_receipts()
        self.fail_when = "after"
        with self.assertRaises(ConnectionResetError):
            follower.replace(self.args, self.spec)
        self.assertEqual(self.ops[-1]["expectedOwnerIncarnation"], self.live["client"]["incarnation"])
        rows = {m["service"]: m for m in pod_inventory.member_rows(self.state, host.load(self.state / "state.json"), False)}
        self.assertEqual(rows["editor"]["networkMode"], "container:" + self.next_id)
        self.fail_when = None
        self.assertEqual(follower.replace(self.args, self.spec)["staleFollowerOwners"], {})
        self.assertEqual(self.live["db"], bystander)
        self.assertEqual([m["member"] for m in self.ops], ["client", "client", "sidecar", "editor"])
        self.rows[successor]["removingFollower"] = True
        self.args.owner_engine_id = self.next_id
        self.save_receipts()
        self.assertNotIn("editor", follower.remove(self.args)["members"])

    def test_group_refuses_running_follower_stale_receipt_changed_root_and_incomplete_roster(self):
        self.prepare_group()
        self.live["editor"]["state"] = "running"
        with self.assertRaisesRegex(ValueError, "Stop every enrolled"):
            follower.replace(self.args, self.spec, new_owner=True)
        self.live["editor"]["state"] = "created"
        self.group.remove("editor")
        with self.assertRaisesRegex(ValueError, "follower roster changed"):
            follower.replace(self.args, self.spec, new_owner=True)
        self.group.append("editor")
        self.rows[self.next_id]["ownerFollowers"]["editor"] = self.sidecar
        self.save_receipts()
        with self.assertRaisesRegex(ValueError, "follower receipt changed"):
            follower.replace(self.args, self.spec, new_owner=True)
        self.assertFalse(self.ops)
        self.rows[self.next_id]["ownerFollowers"]["editor"] = self.old
        self.save_receipts()
        self.fail_when = "before"
        with self.assertRaises(ConnectionResetError):
            follower.replace(self.args, self.spec, new_owner=True)
        self.editor_root.rename(self.path / "retained")
        self.clone(None, self.editor_root)
        with self.assertRaisesRegex(ValueError, "follower identity changed"):
            follower.replace(self.args, self.spec, new_owner=True)
        self.assertEqual(len(self.ops), 1)

    def test_stale_boot_follower_removal_replays_with_its_retired_owner_and_keeps_attached_data(self):
        self.prepare_group()
        follower.replace(self.args, self.spec, new_owner=True)
        del self.rows[self.new]
        self.rows[self.old]["removingFollower"] = True
        self.save_receipts()
        self.args.service, self.args.engine_id, self.args.owner_engine_id = "editor", self.old, self.next_id
        with self.assertRaisesRegex(ValueError, "Stop the added service"):
            follower.remove(self.args)
        self.args.owner_engine_id = self.new
        self.fail_when = "after"
        with self.assertRaises(ConnectionResetError):
            follower.remove(self.args)
        self.fail_when = None
        result = follower.remove(self.args)
        self.assertNotIn("editor", result["members"])
        self.assertEqual(result["staleFollowerOwners"], {"sidecar": self.new})
        self.assertEqual([m["op"] for m in self.ops], ["replace-owner", "remove-follower"])
        with self.assertRaisesRegex(ValueError, "attached"):
            host.require_detached_volume(self.state, host.load(self.state / "state.json"), "data")
        self.assertTrue(self.editor_volume.exists())

    def test_enroll_after_lost_reply_and_remove_after_lost_request_then_readd(self):
        self.prepare_add()
        self.fail_when = "after"
        with self.assertRaises(ConnectionResetError):
            follower.add(self.args, self.spec)
        rows = {r["service"]: r for r in pod_inventory.member_rows(self.state, host.load(self.state / "state.json"), False)}
        self.assertEqual(set(rows), {"db", "editor", "client"})
        self.assertEqual((rows["client"]["id"], rows["client"]["networkMode"]), (self.new, "container:" + self.owner))
        self.fail_when = None
        self.assertEqual(follower.add(self.args, self.spec)["engineContainerIDs"]["client"], self.new)
        self.assertEqual(len(self.ops), 1)
        self.rows[self.new]["removingFollower"] = True
        self.save_receipts()
        disk = Path(self.ops[0]["replacement"]["rootfs"])
        self.fail_when = "before"
        with self.assertRaises(ConnectionResetError):
            follower.remove(self.args)
        self.assertTrue(disk.exists())
        self.fail_when = "after"
        with self.assertRaises(ConnectionResetError):
            follower.remove(self.args)
        self.fail_when = None
        self.assertNotIn("client", follower.remove(self.args)["engineContainerIDs"])
        self.assertNotIn("client", follower.remove(self.args)["members"])
        self.assertFalse(disk.exists())
        self.assertEqual(self.ops[1], self.ops[2])
        self.assertEqual(len(self.ops), 3)
        cid = "7" * 64
        original = self.args.engine_id
        self.rows[cid] = dict(self.rows.pop(original), id=cid, removingFollower=False)
        self.save_receipts()
        self.spec["engineContainerIDs"]["client"]["id"] = self.config["engineContainerIDs"]["client"] = self.args.engine_id = cid
        self.assertEqual(follower.add(self.args, self.spec)["engineContainerIDs"],
                         {"db": self.owner, "editor": self.old, "client": cid})
        self.args.engine_id = original
        with self.assertRaisesRegex(ValueError, "exact dynamically enrolled"):
            follower.remove(self.args)

    def test_recreated_dynamic_follower_preserves_owner_and_detaches_successor(self):
        self.prepare_add()
        follower.add(self.args, self.spec)
        original = self.args.engine_id
        cid = "8" * 64
        self.rows[original]["removed"] = True
        desired = dict(self.config["members"][-1], command=["updated"])
        self.config["members"][-1] = desired
        self.rows[cid] = dict(self.rows[original], id=cid, removed=False, member=desired, replaces=original)
        self.save_receipts()
        self.spec["engineContainerIDs"]["client"]["id"] = self.config["engineContainerIDs"]["client"] = cid
        self.args.previous_engine_id, self.args.engine_id = original, cid
        self.fail_when = "after"
        with self.assertRaises(ConnectionResetError):
            follower.replace(self.args, self.spec)
        rows = {r["service"]: r for r in pod_inventory.member_rows(self.state, host.load(self.state / "state.json"), False)}
        self.assertEqual((rows["client"]["id"], rows["client"]["command"]), (cid, ["updated"]))
        self.fail_when = None
        self.assertEqual(follower.replace(self.args, self.spec)["engineContainerIDs"]["client"], cid)
        self.assertFalse(Path(self.ops[0]["replacement"]["rootfs"]).exists())
        self.rows[cid]["removingFollower"] = True
        self.save_receipts()
        self.assertEqual(follower.remove(self.args)["engineContainerIDs"], {"db": self.owner, "editor": self.old})
        self.assertFalse(Path(self.ops[1]["replacement"]["rootfs"]).exists())

    def test_enrollment_rejects_stale_identity_edited_bystander_and_definite_rejection(self):
        self.prepare_add()
        self.args.generation = "0" * 24
        with self.assertRaisesRegex(ValueError, "identity changed"):
            follower.add(self.args, self.spec)
        self.args.generation = self.gen
        self.config["members"][0]["command"] = ["changed"]
        with self.assertRaisesRegex(ValueError, "Other members"):
            follower.add(self.args, self.spec)
        self.config["members"][0]["command"] = ["db"]
        self.rows[self.new]["enrollment"]["ownerID"] = self.old
        self.save_receipts()
        with self.assertRaisesRegex(ValueError, "identity changed"):
            follower.add(self.args, self.spec)
        self.assertFalse(self.ops)
        self.rows[self.new]["enrollment"]["ownerID"] = self.owner
        self.save_receipts()
        self.fail_when = "reject"
        with self.assertRaisesRegex(host.SupervisorRejected, "rejected candidate"):
            follower.add(self.args, self.spec)
        self.assertNotIn("pendingFollower", host.load(self.state / "state.json"))
        self.assertFalse(Path(self.ops[-1]["replacement"]["rootfs"]).exists())
        self.fail_when = "before"
        with self.assertRaises(ConnectionResetError):
            follower.add(self.args, self.spec)
        self.fail_when = None
        follower.add(self.args, self.spec)
        self.assertEqual(self.ops[-1], self.ops[-2])
        self.assertNotEqual(self.ops[-1]["incarnation"], self.ops[0]["incarnation"])

    def test_only_already_enrolled_owner_directory_grants_can_be_reused(self):
        original = {"kind": "directory", "destination": "/src", "source": str(self.home), "readOnly": True}
        self.boot["members"][1]["mounts"] = [original]
        host.save(self.path / "config.json", self.boot)
        candidate = {"name": "other", "namespaceOwner": "db", "mounts": [dict(original, destination="/client/src")]}
        follower.validate_grants(self.path, candidate)
        candidate["mounts"][0]["readOnly"] = False
        with self.assertRaisesRegex(ValueError, "access was not enrolled"):
            follower.validate_grants(self.path, candidate)
        candidate["mounts"] = [dict(original, source=str(self.path))]
        with self.assertRaisesRegex(ValueError, "not enrolled"):
            follower.validate_grants(self.path, candidate)
        candidate["mounts"] = [dict(original, destination="/proc/test")]
        with self.assertRaisesRegex(ValueError, "already shared"):
            follower.validate_grants(self.path, candidate)

    def test_live_owner_inventory_reconciles_lost_replies_and_retires_only_its_vm_disks(self):
        self.prepare_add(independent=True)
        bind = self.home / "workspace"
        bind.mkdir()
        volumes = self.state / "volumes"
        volumes.mkdir(mode=0o700)
        volume = volumes / "tools.ext4"
        self.clone(None, volume)
        host.save(self.state / "volumes.json", {"tools": {"stage": ".new-" + "b" * 24, "inode": host.identify(volume)}})
        mounts = self.config["members"][-1]["mounts"]
        mounts.extend([{"source": str(bind), "kind": "directory", "destination": "/src", "readOnly": False},
                       {"source": "tools", "kind": "ext4", "destination": "/data", "readOnly": False, "noCopy": True}])
        self.save_receipts()
        self.fail_when = "after"
        with self.assertRaises(ConnectionResetError):
            follower.add(self.args, self.spec, new_owner=True)
        record = host.load(self.state / "state.json")
        nonce = record["pendingFollower"]["incarnation"]
        files = [*follower.files(self.path, nonce), *follower.owner_disks(self.path, nonce).values()]
        self.assertEqual(len(set(f.stat().st_ino for f in files)), 5)
        candidate = self.ops[0]["replacement"]
        self.assertEqual(candidate["mounts"][1]["source"], str(volume))
        self.assertNotIn("noCopy", candidate["mounts"][1])
        rows = {r["service"]: r for r in pod_inventory.member_rows(self.state, record, False)}
        self.assertEqual((rows["client"]["id"], rows["client"]["networkMode"]), (self.new, "demo_net"))
        self.assertEqual(rows["client"]["endpoints"][0]["id"], "9" * 64)
        self.assertEqual(rows["db"]["generation"], self.gen)
        rm_volume = SimpleNamespace(action="remove-volume", state_dir=self.state, volume="tools")
        with self.assertRaisesRegex(ValueError, "attached"):
            host.control(rm_volume)
        self.assertTrue(volume.exists())
        self.fail_when = None
        result = follower.add(self.args, self.spec, new_owner=True)
        self.assertEqual(result["engineNetworkIDs"], self.boot["engineNetworkIDs"])
        self.assertEqual(result["engineContainerIDs"]["client"], self.new)
        self.assertEqual(len(self.ops), 1)
        with self.assertRaisesRegex(ValueError, "attached"):
            host.control(rm_volume)
        ro = {"kind": "directory", "source": str(bind), "destination": "/client", "readOnly": True}
        follower.validate_grants(self.path, {"name": "another", "namespaceOwner": "client", "mounts": [ro]},
                                 host.load(self.state / "state.json"))
        self.rows[self.new]["removingFollower"] = True
        self.save_receipts()
        self.fail_when = "after"
        with self.assertRaises(ConnectionResetError):
            follower.remove(self.args, new_owner=True)
        self.assertTrue(all(f.exists() for f in files))
        self.fail_when = None
        self.assertEqual(follower.remove(self.args, new_owner=True)["engineContainerIDs"], self.boot["engineContainerIDs"])
        record = host.load(self.state / "state.json")
        self.assertEqual(record["engineTopology"], self.record["engineTopology"])
        self.assertFalse(any(f.exists() for f in files))
        self.assertTrue(volume.exists())
        self.assertEqual(follower.remove(self.args, new_owner=True)["addedOwners"], [])
        self.assertEqual(len(self.ops), 2)
        self.assertEqual(host.control(rm_volume), {"removed": "tools"})
        self.assertFalse(volume.exists())

    def test_owner_enrollment_rejects_follower_receipt_scope_change_and_stale_support_disk(self):
        self.prepare_add(independent=True)
        self.config["engineNetworkIDs"]["demo_net"] = "8" * 64
        with self.assertRaisesRegex(ValueError, "Other members"):
            follower.add(self.args, self.spec, new_owner=True)
        self.config["engineNetworkIDs"]["demo_net"] = "9" * 64
        self.rows[self.new]["enrollment"] = {"generation": self.gen, "ownerID": self.owner}
        self.save_receipts()
        with self.assertRaisesRegex(ValueError, "enrollment identity"):
            follower.add(self.args, self.spec, new_owner=True)
        self.assertFalse(self.ops)
        self.rows[self.new]["enrollment"] = {"generation": self.gen, "kind": "owner"}
        self.save_receipts()
        self.fail_when = "before"
        with self.assertRaises(ConnectionResetError):
            follower.add(self.args, self.spec, new_owner=True)
        nonce = self.ops[0]["incarnation"]
        files = follower.owner_disks(self.path, nonce)
        files["init"].rename(self.path / "saved")
        self.clone(None, files["init"])
        self.fail_when = None
        with self.assertRaisesRegex(ValueError, "support disk identity"):
            follower.add(self.args, self.spec, new_owner=True)
        self.assertEqual(len(self.ops), 1)

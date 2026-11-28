"""Docker create keeps the original ARM64 image independently of subsequent tag/stock snapshot changes."""
from concurrent.futures import ThreadPoolExecutor, TimeoutError
import hashlib
import json
import os
from pathlib import Path
import shutil
import tempfile
import threading
import unittest
from unittest.mock import patch

import engine_images
import host
from pod_inventory import docker_mount


class EngineImagePinTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.home = self.root / "home"
        self.home.mkdir(mode=0o700)
        self.state = self.home / "pods/project"
        self.base = self.home / "engine-images/project"
        self.store = self.root / "stock"
        self.blobs = self.store / "content/blobs/sha256"
        self.blobs.mkdir(parents=True)
        (self.store / "kernels").mkdir()
        (self.store / "kernels/default.kernel-arm64").write_bytes(b"kernel")
        self.img, self.child = self.image("first")
        self.init, _ = self.image("init")
        pins = json.loads((host.PACKAGE / "Package.resolved").read_bytes())["pins"]
        sdk = next(p["state"]["version"] for p in pins if p["identity"] == "containerization")
        self.refs = {"docker.io/library/app:local": self.img, "ghcr.io/apple/containerization/vminit:" + sdk: self.init}
        self.write_refs()
        self.cid = "a" * 64
        self.owner = engine_images.owner(self.state, "app", self.cid, "app:local", self.img["digest"])

    def blob(self, doc):
        raw = json.dumps(doc, separators=(",", ":")).encode()
        sha = hashlib.sha256(raw).hexdigest()
        (self.blobs / sha).write_bytes(raw)
        return {"digest": "sha256:" + sha, "size": len(raw)}

    def image(self, value):
        config = self.blob({"os": "linux", "architecture": "arm64", "config": {"Cmd": [value], "Env": ["TAG=" + value]}})
        manifest = self.blob({"config": config, "layers": []})
        index = self.blob({"manifests": [dict(manifest, platform={"os": "linux", "architecture": "arm64"})]})
        directory = self.store / "snapshots" / manifest["digest"][7:]
        directory.mkdir(parents=True)
        disk = directory / "snapshot"
        disk.write_bytes(value.encode())
        (directory / "snapshot-info").write_text(json.dumps({"source": str(disk), "destination": "/",
                                                             "type": {"block": {"format": "ext4"}}}))
        return index, manifest

    def write_refs(self):
        (self.store / "state.json").write_text(json.dumps(self.refs))

    def plan(self, pin):
        ident = {"id": self.cid, "imageID": self.img["digest"]}
        if pin:
            ident["pinned"] = True
        return {"id": "project", "cpus": 1, "memoryMiB": 256, "members": [
            {"name": "app", "image": "app:local", "namespaceOwner": "app", "networkAttachments": [{"name": "project_default"}]}],
                "engineContainerIDs": {"app": ident}, "engineNetworkIDs": {"project_default": "b" * 64},
                "projectNetworks": ["project_default"], "projectNetworkKeys": {"project_default": "default"}}

    @patch("host.subprocess.check_output", return_value=str(8 << 30))
    def test_selected_engine_vm_memory_default_and_explicit_plan(self, _):
        plan = self.plan(False)
        self.assertEqual(host.resolve(plan, self.store)[0]["memoryMiB"], 256)
        del plan["memoryMiB"]
        self.assertEqual(host.resolve(plan, self.store)[0]["memoryMiB"], 2048)
        del plan["engineContainerIDs"], plan["engineNetworkIDs"]
        self.assertEqual(host.resolve(plan, self.store)[0]["memoryMiB"], 1024)

    @patch("host.subprocess.check_output", return_value=str(8 << 30))
    def test_engine_plan_preserves_empty_bridge_identity_and_rejects_unknown_attachment(self, _):
        plan = self.plan(False)
        plan["projectNetworks"].append("project_unused")
        plan["engineNetworkIDs"]["project_unused"] = "c" * 64
        plan["projectNetworkKeys"]["project_unused"] = "unused"
        config, *_ = host.resolve(plan, self.store)
        self.assertEqual(config["engineNetworkIDs"], plan["engineNetworkIDs"])
        self.assertEqual(config["projectNetworkKeys"], plan["projectNetworkKeys"])
        plan["members"][0]["networkAttachments"][0]["name"] = "project_foreign"
        with self.assertRaisesRegex(ValueError, "Unknown project network attachment"):
            host.resolve(plan, self.store)

    def test_create_pin_survives_retag_gc_and_cold_resolution(self):
        disk, manifest, defaults = engine_images.prepare(self.state, self.store, self.owner)
        self.assertNotEqual(disk.stat().st_ino, (self.store / "snapshots" / manifest[7:] / "snapshot").stat().st_ino)
        self.assertEqual(manifest, self.child["digest"])
        self.assertEqual(defaults["Cmd"], ["first"])
        # Both the original manifest and its snapshot disappear from the stock store.
        self.refs["docker.io/library/app:local"], _ = self.image("second")
        self.write_refs()
        shutil.rmtree(self.store / "snapshots" / manifest[7:])
        (self.blobs / manifest[7:]).unlink()
        (self.blobs / self.img["digest"][7:]).unlink()
        self.assertEqual(engine_images.prepare(self.state, self.store, self.owner)[0], disk)
        cfg, _, roots, pins, _ = host.resolve(self.plan(True), self.store, self.base)
        self.assertEqual(roots["app"].read_bytes(), b"first")
        self.assertEqual(cfg["members"][0]["command"], ["first"])
        self.assertEqual(cfg["members"][0]["docker"]["imageID"], self.img["digest"])
        self.assertEqual(pins["service:app"], manifest)
        with self.assertRaisesRegex(ValueError, "changed since Docker container creation"):
            host.resolve(self.plan(False), self.store)
        engine_images.release(self.state, self.owner)
        engine_images.release(self.state, self.owner)
        self.assertEqual(list(self.base.iterdir()), [])
        with self.assertRaises(FileNotFoundError):
            host.resolve(self.plan(True), self.store, self.base)

    def test_fail_closed_and_protect_foreign_directory(self):
        engine_images.prepare(self.state, self.store, self.owner)
        with self.assertRaisesRegex(ValueError, "ownership changed"):
            engine_images.release(self.state, dict(self.owner, service="different"))
        root = self.base / self.cid
        meta = json.loads((root / "metadata.json").read_bytes())
        altered = dict(meta, config=meta["config"].replace("first", "other"))
        host.save(root / "metadata.json", altered)
        with self.assertRaisesRegex(ValueError, "metadata digest"):
            host.resolve(self.plan(True), self.store, self.base)
        host.save(root / "metadata.json", meta)
        (root / "unexpected").write_text("preserve")
        with self.assertRaisesRegex(ValueError, "Unexpected files"):
            engine_images.release(self.state, self.owner)
        self.assertEqual((root / "unexpected").read_text(), "preserve")
        (root / "unexpected").unlink()
        (root / "root.ext4").chmod(0o600)
        (root / "root.ext4").write_bytes(b"foreign")
        with self.assertRaisesRegex(ValueError, "Pinned image disk changed"):
            engine_images.release(self.state, self.owner)

    def test_external_volume_uses_registered_directory_across_members(self):
        engine_images.prepare(self.state, self.store, self.owner)
        other_id = "c" * 64
        engine_images.prepare(self.state, self.store, dict(self.owner, service="peer", id=other_id))
        directory = self.home / "volumes/shared-cache/_data"
        directory.parent.parent.mkdir(mode=0o700)
        directory.parent.mkdir(mode=0o700)
        directory.mkdir(mode=0o755)
        receipt = {"Name": "shared-cache", "Driver": "local", "Scope": "local", "Options": {}, "Mountpoint": str(directory)}
        host.save(self.home / "state.json", {"Schema": 1, "Volumes": {"shared-cache": receipt}})
        plan = self.plan(True)
        app = plan["members"][0]
        mount = {"type": "volume", "source": "shared-cache", "destination": "/cache",
                 "externalDirectory": host.identify(directory)}
        app["mounts"] = [mount]
        plan["members"].append({"name": "peer", "image": app["image"], "namespaceOwner": "app",
                                "mounts": [dict(mount, readOnly=True)]})
        plan["engineContainerIDs"]["peer"] = dict(plan["engineContainerIDs"]["app"], id=other_id)
        cfg, *_ = host.resolve(plan, self.store, self.base)
        for member in cfg["members"]:
            attached, = member["mounts"]
            self.assertEqual(attached["source"], str(directory))
            self.assertEqual(attached["kind"], "directory")
            inspected = docker_mount(attached)
            self.assertEqual((inspected["Type"], inspected["Name"], inspected["RW"]),
                             ("volume", "shared-cache", member["name"] == "app"))
        directory.rename(directory.with_name("old"))
        directory.mkdir()
        with self.assertRaisesRegex(ValueError, "backing was replaced"):
            host.resolve(plan, self.store, self.base)
        directory.rmdir()
        directory.symlink_to(directory.with_name("old"), target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "backing was replaced"):
            host.resolve(plan, self.store, self.base)
        directory.unlink()
        directory.with_name("old").rename(directory)
        host.save(self.home / "state.json", {"Schema": 1, "Volumes": {}})
        with self.assertRaisesRegex(ValueError, "Missing local directory volume"):
            host.resolve(plan, self.store, self.base)

    def test_interrupted_prepare_and_release_recover_by_identity(self):
        path = self.base / self.cid
        engine_images.prepare(self.state, self.store, self.owner)
        # Interrupt just before installation of an already complete clone.
        path.rename(self.base / (".prepare-" + self.cid))
        self.refs["docker.io/library/app:local"], _ = self.image("second")
        self.write_refs()
        self.assertEqual(engine_images.prepare(self.state, self.store, self.owner)[0].read_bytes(), b"first")
        tomb = self.base / (".remove-" + self.cid)
        path.rename(tomb)
        (tomb / "root.ext4").unlink()
        engine_images.release(self.state, self.owner)
        self.assertEqual(list(self.base.iterdir()), [])
        with self.assertRaisesRegex(ValueError, "Image reference changed"):
            engine_images.prepare(self.state, self.store, self.owner)
        self.assertFalse(path.exists())

    def test_uncommitted_prepare_and_concurrent_release(self):
        self.base.mkdir(parents=True, mode=0o700)
        (self.home / "engine-images").chmod(0o700)
        unfinished = self.base / (".prepare-" + self.cid)
        unfinished.mkdir(mode=0o700)
        (unfinished / "owner.tmp").touch(mode=0o600)
        with ThreadPoolExecutor(2) as pool:
            both = [pool.submit(engine_images.prepare, self.state, self.store, self.owner) for _ in range(2)]
            files = [job.result(5)[0] for job in both]
            self.assertEqual(files, [self.base / self.cid / "root.ext4"] * 2)
            waiting = threading.Event()

            def retire():
                waiting.set()
                engine_images.release(self.state, self.owner)

            with engine_images.cache_lock(self.state, shared=True):
                job = pool.submit(retire)
                self.assertTrue(waiting.wait(1))
                with self.assertRaises(TimeoutError):
                    job.result(0.05)
            job.result(5)
        self.assertEqual(list(self.base.iterdir()), [])

"""Offline pod control, image selection and persistence regressions. No VM or stock service."""
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import host


FAKE = """#!/usr/bin/env python3
import base64,json,os,socket,sys
from pathlib import Path
if sys.argv[1] == "--create-volume":
    Path(sys.argv[2]).write_bytes(b"fresh disk")
    raise SystemExit
if sys.argv[1] == "pod-seed-volume":
    Path(sys.argv[sys.argv.index("--output")+1]).write_bytes(b"from image")
    raise SystemExit
path=Path(sys.argv[1]); server=socket.socket(socket.AF_UNIX)
server.bind(str(path/"control.sock")); os.chmod(path/"control.sock",0o600); server.listen()
while True:
    conn,_=server.accept()
    with conn, conn.makefile("rb") as stream:
        m=json.loads(stream.readline())
        if m["op"]=="status": data={"members":{"db":{"state":"running"},"app":{"state":"running"}}}
        elif m["op"] in ("exec","logs"):
            out,err=(json.dumps(m["command"]),"sample error") if m["op"]=="exec" else ("app log","db log")
            data={"stdoutBase64":base64.b64encode(out.encode()).decode(),"stderrBase64":base64.b64encode(err.encode()).decode(),
                  "stderrDroppedBytes":0,"stdoutDroppedBytes":0}
            if m["op"]=="exec": data["exitCode"]=7
        else: data={}
        conn.sendall((json.dumps(dict(data,ok=True))+"\\n").encode())
    if m["op"]=="stop": break
"""


class PodHostTests(unittest.TestCase):
    def test_debugger_grants_require_a_capable_supervisor(self):
        host.check_member_security({}, [{"name": "db"}])
        for key in ("sysPtrace", "seccompUnconfined"):
            members = [{"name": "db"}, {"name": "workspace", key: True}]
            with self.assertRaisesRegex(ValueError, "debugger process options"):
                host.check_member_security({}, members)
            host.check_member_security({"supportsMemberSecurityOptions": True}, members)

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir="/private/tmp" if sys.platform == "darwin" else None)
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name).resolve()
        self.state = self.base / "project"
        self.state.mkdir(mode=0o700)
        self.helper = self.base / "supervisor"
        self.helper.write_text(FAKE.replace("/usr/bin/env python3", sys.executable))
        self.helper.chmod(0o700)
        self.disk = self.base / "snapshot"
        self.disk.write_bytes(b"immutable fixture")
        self.pin = "sha256:" + "a" * 64
        self.spec = {"id": "project", "members": [{"name": "db", "image": "postgres",
                     "mounts": [{"type": "volume", "source": "project_data", "destination": "/data"}]},
                     {"name": "app", "image": "python"}]}
        self.args = SimpleNamespace(state_dir=self.state, store=self.base, supervisor=self.helper)

    def resolve(self, spec, store):
        members = []
        for member in spec["members"]:
            mounts = [dict(source=m["source"], destination=m["destination"], readOnly=False, kind="ext4", noCopy=False)
                      for m in member.get("mounts", [])]
            members.append(dict(name=member["name"], mounts=mounts, command=["serve", "--foreground"],
                                environment=["PRIVATE=test-only"], workingDir="/srv", user="0:0",
                                docker={"image": member["image"], "entrypoint": ["serve"],
                                        "labels": {"devcontainer.local_folder": "/src"}}))
        return (dict(id=spec["id"], members=members), self.disk, {m["name"]: self.disk for m in members},
                {"init": self.pin, **{"service:" + m["name"]: self.pin for m in members}}, "test-settings")

    def cli(self, action, *args, expected=0):
        result = subprocess.run([sys.executable, "-B", host.PACKAGE / "host.py", action, "--state-dir", self.state,
                                 *args], text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, expected, result.stderr)
        return result

    def test_process_defaults_and_explicit_overrides(self):
        left = {"environment": {"Z": "last", "A": "first"}}
        right = {"environment": {"A": "first", "Z": "last"}}
        self.assertEqual(host.process_config(left, {"Cmd": ["sleep"]}),
                         host.process_config(right, {"Cmd": ["sleep"]}))
        image = {"User": "postgres", "Entrypoint": ["/entry"], "Cmd": ["serve"], "WorkingDir": "/data",
                 "Env": ["A=from image", "B=remove"]}
        member = host.process_config({"environment": {"B": None, "C": "keep space"}}, image)
        self.assertEqual(member["command"], ["/entry", "serve"])
        self.assertEqual(member["environment"], ["A=from image", "C=keep space"])
        self.assertEqual((member["user"], member["workingDir"]), ("postgres", "/data"))
        self.assertEqual(host.process_config({"entrypoint": ["one"]}, image)["command"], ["one"])
        self.assertEqual(host.process_config({"entrypoint": [], "command": ["two"]}, image)["command"], ["two"])

    def test_reconnect_persist_and_protect_changed_disk(self):
        def copy_clone(source, dest):
            shutil.copyfile(source, dest)
            dest.chmod(0o600)
        mode = os.umask(0o077)
        self.addCleanup(os.umask, mode)
        with patch.object(host, "resolve", self.resolve), patch.object(host, "supervisor_path", return_value=self.helper), \
                patch.object(host, "clone", copy_clone), patch.dict(os.environ, DOCKAIR_POD_DOCKAIR=str(self.helper)):
            try:
                try:
                    first = host.up(self.args, self.spec)
                except ValueError as error:
                    log = self.state / "last-start.log"
                    self.fail(str(error) + ("\n" + log.read_text() if log.exists() else ""))
                path = Path(host.load(self.state / "state.json")["directory"])
                legacy = host.load(path / "config.json")
                for member in legacy["members"]:
                    member.pop("docker")
                host.save(path / "config.json", legacy)
                again = host.up(self.args, self.spec)
                self.assertEqual(first["generation"], again["generation"])
                self.assertEqual(host.load(path / "config.json")["members"][1]["docker"]["image"], "python")
                disks = [path / name for name in ("init.ext4", "root-0.ext4", "root-1.ext4")]
                self.assertEqual(len(set(p.stat().st_ino for p in [self.disk, *disks])), 4)
                disk = self.state / "volumes/project_data.ext4"
                self.assertEqual(disk.read_bytes(), b"from image")
                disk.write_bytes(b"existing user rows")
                self.assertIn("attached", self.cli("remove-volume", "--volume", "project_data", expected=75).stderr)
                disk.rename(disk.with_suffix(".attached"))
                disk.write_bytes(b"different backing")
                try:
                    self.assertIn("identity changed", self.cli("remove-volume", "--volume", "project_data", expected=1).stderr)
                finally:
                    disk.unlink()
                    disk.with_suffix(".attached").rename(disk)
                self.assertEqual(json.loads(self.cli("status").stdout)["state"], "running")
                from pod_inventory import inventory
                listed = inventory(self.base, False)
                self.assertEqual([row["service"] for row in listed], ["db", "app"])
                self.assertEqual(listed[1]["networkMode"], "container:" + listed[0]["id"])
                self.assertEqual(listed[1]["labels"]["com.docker.compose.project"], "project")
                self.assertNotIn("PRIVATE", json.dumps(listed))
                detailed = inventory(self.base, True)
                self.assertEqual(detailed[1]["id"], listed[1]["id"])
                self.assertEqual(detailed[1]["environment"], ["PRIVATE=test-only"])
                self.assertEqual(detailed[0]["mounts"][0]["Name"], "project_data")
                response = self.cli("exec", "--service", "db", "--", "example", "-q", "a b", "", expected=7)
                self.assertEqual(json.loads(response.stdout), ["example", "-q", "a b", ""])
                self.assertEqual(response.stderr, "sample error")
                self.assertEqual(self.cli("logs", "--service", "app").stdout, "app log")
                self.cli("logs", "--service", "app", "--generation", first["generation"], "--docker-stream", expected=3)
                self.cli("down")
                self.assertEqual(inventory(self.base, True), [])
                self.assertFalse(path.exists())
                self.assertEqual(disk.read_bytes(), b"existing user rows")
                second = host.up(self.args, self.spec)
                self.assertNotEqual(second["generation"], first["generation"])
                stale = self.cli("logs", "--service", "app", "--generation", first["generation"], "--docker-stream", expected=1)
                self.assertIn("generation changed", stale.stderr)
                self.assertNotEqual(inventory(self.base, False)[1]["id"], listed[1]["id"])
                self.assertEqual(disk.read_bytes(), b"existing user rows")
                self.cli("down")
                # Occupying the canonical path is insufficient authority to remove a different inode.
                original = disk.with_suffix(".original")
                disk.rename(original)
                disk.write_bytes(b"foreign")
                refused = self.cli("down", "--volumes", expected=1)
                self.assertIn("identity changed", refused.stderr)
                self.assertEqual(disk.read_bytes(), b"foreign")
                disk.unlink()
                original.rename(disk)
                self.cli("down", "--volumes")
                self.assertFalse(disk.exists())
            finally:
                self.cli("down")

    def test_restart_config_and_registry_name(self):
        self.assertEqual(host.reference("postgres:18"), "docker.io/library/postgres:18")
        self.assertEqual(host.reference("registry.test:5000/team/db"), "registry.test:5000/team/db:latest")
        self.assertEqual(host.process_config({"restart": "unless-stopped", "command": ["sleep"]}, {})["restart"],
                         "unless-stopped")
        with self.assertRaises(ValueError):
            host.guest_path("/../outside")


class PodImageTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.store = Path(tmp.name).resolve()
        self.blobs = self.store / "content/blobs/sha256"
        self.blobs.mkdir(parents=True)
        self.layer = self.blob(b"layer")
        self.config = self.blob({"os": "linux", "architecture": "arm64", "config": {"Cmd": ["sleep"]}})
        self.manifest = self.blob({"config": self.config, "layers": [self.layer]})
        self.index = self.index_for(self.manifest)
        self.alias = "docker.io/library/app:local"
        self.refs = {self.alias: self.index}
        self.state = self.store / "state.json"
        self.state.write_text(json.dumps(self.refs))
        self.folder = self.store / "snapshots" / self.manifest["digest"][7:]
        self.disk = self.folder / "snapshot"
        self.info = self.folder / "snapshot-info"
        self.cli = str(self.store / "dockair")
        patches = ExitStack()
        self.addCleanup(patches.close)
        patches.enter_context(patch.dict(os.environ, DOCKAIR_POD_DOCKAIR=self.cli))
        patches.enter_context(patch.object(host, "STOCK_STORE", self.store))
        self.run_cli = patches.enter_context(patch.object(host.subprocess, "run"))

    def blob(self, value):
        data = value if isinstance(value, bytes) else json.dumps(value).encode()
        digest = hashlib.sha256(data).hexdigest()
        (self.blobs / digest).write_bytes(data)
        return {"digest": "sha256:" + digest, "size": len(data)}

    def index_for(self, manifest):
        return self.blob({"manifests": [dict(manifest, platform={"os": "linux", "architecture": "arm64"})]})

    def publish(self, *_args, **_kwargs):
        self.folder.mkdir(parents=True)
        self.disk.write_bytes(b"snapshot")
        self.info.write_text(json.dumps({"source": str(self.disk), "destination": "/", "type": {"block": {"format": "ext4"}}}))

    def select(self, raw="app:local"):
        return host.selected_image(self.store, self.refs, raw)

    def test_missing_snapshot_and_reuse_through_tags_and_digest_aliases(self):
        # An older tag in the same repository has neither the requested digest nor a snapshot.
        wrong = self.index_for(self.blob({"config": self.config, "layers": []}))
        self.refs = {"docker.io/library/app:old": wrong, **self.refs}
        self.state.write_text(json.dumps(self.refs))
        self.run_cli.side_effect = self.publish
        expected = (self.disk, self.manifest["digest"], {"Cmd": ["sleep"]})
        for raw in ("app@" + self.manifest["digest"], "app@" + self.index["digest"], "app:local"):
            self.assertEqual(self.select(raw), expected)
        self.run_cli.assert_called_once_with(
            [self.cli, "pod-unpack-image", "--store", str(self.store), "--reference", self.alias, "--root-digest", self.index["digest"],
             "--manifest-digest", self.manifest["digest"]], check=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)

    def test_custom_store_and_standalone_host_require_prepared_snapshots(self):
        with patch.object(host, "STOCK_STORE", self.store / "another-store"):
            with self.assertRaisesRegex(ValueError, "custom store"):
                self.select()
        del os.environ["DOCKAIR_POD_DOCKAIR"]
        with self.assertRaisesRegex(ValueError, "standalone host"):
            self.select()
        self.publish()
        self.assertEqual(self.select()[0], self.disk)
        self.run_cli.assert_not_called()

    def test_partial_or_symlinked_snapshot_is_never_repaired(self):
        self.publish()
        valid = self.info.read_bytes()
        self.info.unlink()
        with self.assertRaisesRegex(ValueError, "snapshot file"):
            self.select()
        self.info.write_text("invalid JSON")
        with self.assertRaises(json.JSONDecodeError):
            self.select()
        self.info.write_text("{}")
        with self.assertRaisesRegex(ValueError, "snapshot mount mismatch"):
            self.select()
        self.info.unlink()
        self.info.symlink_to("absent")
        with self.assertRaisesRegex(ValueError, "snapshot file"):
            self.select()
        self.info.unlink()
        self.info.write_bytes(valid)
        self.disk.unlink()
        with self.assertRaisesRegex(ValueError, "snapshot file"):
            self.select()
        self.disk.symlink_to("absent")
        with self.assertRaisesRegex(ValueError, "snapshot file"):
            self.select()
        shutil.rmtree(self.folder)
        self.folder.symlink_to("absent")
        with self.assertRaisesRegex(ValueError, "snapshot directory"):
            self.select()
        self.run_cli.assert_not_called()

    def test_missing_image_and_corrupt_content_do_not_unpack(self):
        with self.assertRaisesRegex(ValueError, "Prepare the requested"):
            self.select("absent")
        layer = self.blobs / self.layer["digest"][7:]
        layer.unlink()
        with self.assertRaisesRegex(ValueError, "missing regular cached OCI blob"):
            self.select()
        layer.write_bytes(b"wrong")
        with self.assertRaisesRegex(ValueError, "corrupt cached OCI layer"):
            self.select()
        (self.blobs / self.config["digest"][7:]).write_bytes(b"bad config")
        with self.assertRaisesRegex(ValueError, "corrupt cached OCI metadata"):
            self.select()
        self.run_cli.assert_not_called()

    def test_exact_reference_with_wrong_digest_is_rejected(self):
        pinned = self.alias + "@sha256:" + "0" * 64
        self.refs[pinned] = self.index
        with self.assertRaisesRegex(ValueError, "does not match requested digest"):
            self.select(pinned)
        self.run_cli.assert_not_called()

    def test_bare_manifest_root_can_reuse_an_existing_snapshot(self):
        self.refs[self.alias] = self.manifest
        with self.assertRaisesRegex(ValueError, "local image index"):
            self.select()
        self.publish()
        self.assertEqual(self.select(), (self.disk, self.manifest["digest"], {"Cmd": ["sleep"]}))
        self.run_cli.assert_not_called()

    def test_retag_during_unpack_rejects_stale_alias(self):
        def retag(*args, **kwargs):
            self.publish()
            self.state.write_text(json.dumps({self.alias: self.index_for(self.blob({"layers": []}))}))
        self.run_cli.side_effect = retag
        with self.assertRaisesRegex(ValueError, "reference changed during unpack"):
            self.select("app@" + self.index["digest"])

    def test_helper_success_requires_published_snapshot(self):
        with self.assertRaises(host.MissingSnapshot):
            self.select()
        self.run_cli.assert_called_once()

    def test_resolve_orders_nested_mounts_shallowest_first_and_rejects_duplicates(self):
        self.publish()
        kernels = self.store / "kernels"
        kernels.mkdir(parents=True)
        (kernels / "default.kernel-arm64").write_bytes(b"kernel")

        def resolve_mounts(mounts):
            spec = {"id": "project", "members": [
                {"name": "db", "image": "app:local", "mounts": mounts},
                {"name": "app", "image": "app:local", "mounts": []},
            ]}
            with patch.object(host, "selected_image", return_value=(self.disk, self.manifest["digest"], {"Cmd": ["sleep"]})), \
                    patch.object(host.subprocess, "check_output", return_value=str(16 << 30)):
                config, *_ = host.resolve(spec, self.store)
            return [m["destination"] for m in config["members"][0]["mounts"]]

        # Explicit child + parent in reverse order (Postgres 18 VOLUME + Compose child mount).
        self.assertEqual(resolve_mounts([
            {"type": "volume", "source": "pg_data", "destination": "/var/lib/postgresql/data"},
            {"type": "volume", "source": "pg_anon", "destination": "/var/lib/postgresql"},
        ]), ["/var/lib/postgresql", "/var/lib/postgresql/data"])

        # Explicit multi-level reverse order + shallower unrelated destination.
        self.assertEqual(resolve_mounts([
            {"type": "volume", "source": "v_child", "destination": "/a/b/c"},
            {"type": "volume", "source": "v_parent", "destination": "/a/b"},
            {"type": "volume", "source": "v_root", "destination": "/z"},
        ]), ["/z", "/a/b", "/a/b/c"])

        # Sibling prefix lookalikes sort by depth then normalized destination.
        self.assertEqual(resolve_mounts([
            {"type": "volume", "source": "v_extra", "destination": "/var/lib/postgresql-extra"},
            {"type": "volume", "source": "v_child", "destination": "/var/lib/postgresql/data"},
            {"type": "volume", "source": "v_base", "destination": "/var/lib/postgresql"},
        ]), ["/var/lib/postgresql", "/var/lib/postgresql-extra", "/var/lib/postgresql/data"])

        # Exact duplicate destination remains rejected.
        with self.assertRaisesRegex(ValueError, "[Dd]uplicate"):
            resolve_mounts([
                {"type": "volume", "source": "v_one", "destination": "/var/lib/postgresql"},
                {"type": "volume", "source": "v_two", "destination": "/var/lib/postgresql"},
            ])


if __name__ == "__main__":
    unittest.main()

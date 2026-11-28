"""Project name reservations under simultaneous starts. Uses a local fake supervisor."""
import concurrent.futures
from contextlib import ExitStack
import fcntl
import os
from pathlib import Path
import shutil
import sys
import tempfile
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import host
import project_network
from test_host import FAKE


class ProjectNameTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(dir="/private/tmp")
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name).resolve()
        self.pods = self.base / "pods"
        self.pods.mkdir(mode=0o700)
        self.disk = self.base / "snapshot"
        self.disk.touch(mode=0o600)
        self.helper = self.base / "fake"
        fake = FAKE.replace('data={"members":', 'data={"endpoints":{"db":[],"app":[]},"publishedPorts":{},"members":')
        self.helper.write_text(fake.replace("/usr/bin/env python3", sys.executable))
        self.helper.chmod(0o700)
        previous = os.umask(0o077)
        self.addCleanup(os.umask, previous)
        patches = ExitStack()
        self.addCleanup(patches.close)
        patches.enter_context(patch.object(host, "NETWORK_RUN_ROOT", self.base))
        patches.enter_context(patch.object(host, "supervisor_path", return_value=self.helper))
        patches.enter_context(patch.object(host, "clone", shutil.copyfile))
        patches.enter_context(patch.object(host, "resolve", self.resolve))
        self.stock = patches.enter_context(patch.object(project_network, "stock_network_names", return_value=set()))
        self.started = []
        self.addCleanup(self.stop_projects)

    def resolve(self, spec, store):
        names = spec["projectNetworks"]
        members = [dict(name=name, namespaceOwner=name, networkAttachments=[{"name": names[0], "aliases": [name]}],
                        mounts=[], command=["serve"]) for name in ("db", "app")]
        return (dict(id=spec["id"], projectNetworks=names, members=members), self.disk,
                {m["name"]: self.disk for m in members}, {}, "test")

    def args(self, project):
        return SimpleNamespace(state_dir=self.pods / project, store=self.base, supervisor=self.helper,
                               action="down", volumes=False)

    def start(self, project, network):
        result = host.up(self.args(project), {"id": project, "projectNetworks": [network]})
        self.started.append(project)
        return result

    def stop_projects(self):
        for project in set(self.started):
            host.control(self.args(project))

    def test_concurrent_starts_check_pending_claim_and_allow_reuse_after_down(self):
        pending, finish = threading.Event(), threading.Event()

        def prepare(config, work, init, helper):
            if config["id"] == "first":
                pending.set()
                self.assertTrue(finish.wait(8))
            return helper

        with patch.object(project_network, "prepare", prepare), concurrent.futures.ThreadPoolExecutor(2) as pool:
            first = pool.submit(self.start, "first", "shared-name")
            try:
                self.assertTrue(pending.wait(4))
                with self.assertRaisesRegex(ValueError, "first already owns network shared-name"):
                    self.start("second", "SHARED-NAME")
                # A non-overlapping project can start while the first has reserved its name.
                self.assertEqual(set(self.start("other", "own-name")["members"]), {"db", "app"})
            finally:
                finish.set()
            self.assertEqual(set(first.result(timeout=5)["members"]), {"db", "app"})
            self.assertEqual(self.start("first", "shared-name")["state"], "running")
            host.control(self.args("first"))
            self.assertEqual(self.start("second", "shared-name")["state"], "running")

    def test_check_and_claim_are_atomic_across_project_starts(self):
        checked, commit = threading.Event(), threading.Event()
        check_names = project_network.check_network_names

        def pause_before_claim(state, names):
            check_names(state, names)
            if state.name == "first":
                checked.set()
                self.assertTrue(commit.wait(5))

        with patch.object(project_network, "check_network_names", pause_before_claim), \
                patch.object(project_network, "prepare", side_effect=lambda _cfg, _work, _init, helper: helper), \
                concurrent.futures.ThreadPoolExecutor(2) as pool:
            first = pool.submit(self.start, "first", "shared")
            try:
                self.assertTrue(checked.wait(3))
                second = pool.submit(self.start, "second", "shared")
                # The empty check is still protected even before the worker's generation record exists.
                fd = os.open(self.pods, os.O_RDONLY | os.O_DIRECTORY)
                try:
                    with self.assertRaises(BlockingIOError):
                        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                finally:
                    os.close(fd)
                self.assertFalse((self.pods / "first/state.json").exists())
            finally:
                commit.set()
            self.assertEqual(first.result(timeout=5)["state"], "running")
            with self.assertRaisesRegex(ValueError, "first already owns network shared"):
                second.result(timeout=5)

    def test_stock_network_and_stale_generation(self):
        self.stock.return_value = {"native"}
        with self.assertRaisesRegex(ValueError, "stock network already uses native"):
            self.start("project", "native")
        self.assertFalse((self.pods / "project/state.json").exists())
        host.save(self.base / "state.json", {"Schema": 1, "Containers": {},
                                             "Networks": {"old-id": {"Name": "record-only"}}})
        with self.assertRaisesRegex(ValueError, "DockAir network record already uses record-only"):
            self.start("project", "record-only")
        peer = self.pods / "stale"
        with host.project_lock(peer, create=True):
            host.initialize(peer, "stale")
            lease = host.take_lease(peer)
            os.close(lease)
            host.save(peer / "state.json", {"projectNetworking": True, "projectNetworks": ["free"]})
        with patch.object(project_network, "prepare", side_effect=lambda _cfg, _work, _init, helper: helper):
            self.assertEqual(self.start("project", "free")["state"], "running")

    def test_failed_and_legacy_supervisors_release_names(self):
        with patch.object(project_network, "prepare", side_effect=lambda _cfg, _work, _init, helper: helper):
            self.helper.write_text(f"#!{sys.executable}\nraise SystemExit('fixture startup failure')\n")
            log = self.pods / "project/last-start.log"
            with self.assertRaises(ValueError) as failure:
                self.start("project", "retry")
            self.assertIn(str(log), str(failure.exception))
            self.assertIn("fixture startup failure", log.read_text())
            self.helper.write_text(FAKE.replace("/usr/bin/env python3", sys.executable))
            with self.assertRaisesRegex(ValueError, "did not report the project networks"):
                self.start("other", "retry")
            self.assertFalse((self.pods / "other/state.json").exists())


class StockNameTests(unittest.TestCase):
    def test_raw_plan_rejects_reserved_names_before_image_resolution(self):
        for reserved in ("BrIdGe", "default", "DOCKAIR-default", "NONE", "Host"):
            spec = {"id": "project", "members": [], "projectNetworks": [reserved]}
            with self.subTest(name=reserved), patch.object(host.subprocess, "check_output", return_value="1073741824"), \
                    self.assertRaisesRegex(ValueError, "Reserved network name: " + reserved):
                host.resolve(spec, Path("/nonexistent"))

    def test_stock_api_reads_resource_names(self):
        with patch.object(project_network.shutil, "which", return_value="/fixture/container"), \
                patch.object(project_network.subprocess, "run") as run:
            run.return_value = SimpleNamespace(returncode=0, stdout=b'[{"id":"active"}]')
            self.assertEqual(project_network.stock_network_names(), {"active"})
            run.assert_called_once_with(["/fixture/container", "network", "list", "--format", "json"],
                                        capture_output=True, timeout=5)
            run.return_value = SimpleNamespace(returncode=1, stdout=b"")
            self.assertEqual(project_network.stock_network_names(), set())

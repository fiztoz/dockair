import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import packaged_assets as assets


class PodBundleTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bundle = self.root / "relocated" / "dockair-pod"
        self.bundle.mkdir(parents=True)
        for name in assets.FILES:
            path = self.bundle / name
            if name in assets.EXECUTABLES:
                path.write_bytes(name.encode())
                path.chmod(0o755)
            else:
                shutil.copyfile(assets.PACKAGE / name, path)
        (self.bundle / assets.MANIFEST).write_text("".join(
            f"{assets.digest(self.bundle / name)}  {name}\n" for name in assets.FILES))

    def inventory(self):
        # Invoke as a user might, without -B and with no tools on PATH.
        return subprocess.run([sys.executable, self.bundle / "host.py", "inventory",
                               "--state-dir", self.root / "pods"], cwd=self.root,
                              env={"PATH": str(self.root / "empty"), "HOME": os.environ["HOME"]},
                              capture_output=True, text=True)

    def test_relocated_host_and_helpers_work_offline_without_checkout_or_pycache(self):
        run = self.inventory()
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout.strip(), "[]")
        with patch.object(assets, "PACKAGE", self.bundle), patch.object(assets, "packaged", return_value=True):
            for name in assets.EXECUTABLES:
                self.assertEqual(assets.runtime_binary(name), self.bundle / name)
        self.assertEqual({p.name for p in self.bundle.iterdir()}, {*assets.FILES, assets.MANIFEST})

    def test_damaged_or_missing_helper_is_rejected_before_use(self):
        binary = self.bundle / "project-dns"
        binary.write_bytes(b"damaged")
        with patch.object(assets, "PACKAGE", self.bundle), patch.object(assets, "packaged", return_value=True):
            with self.assertRaisesRegex(ValueError, "checksum mismatch: project-dns"):
                assets.runtime_binary(binary.name)
            binary.unlink()
            with self.assertRaisesRegex(ValueError, "missing files"):
                assets.runtime_binary(binary.name)
        self.assertNotEqual(self.inventory().returncode, 0)

    def test_bad_manifest_or_module_is_rejected(self):
        manifest = self.bundle / assets.MANIFEST
        original = manifest.read_bytes()
        manifest.write_bytes(original + original.splitlines(keepends=True)[0])
        self.assertNotEqual(self.inventory().returncode, 0)
        manifest.write_bytes(original)
        (self.bundle / "pod_inventory.py").write_text("raise AssertionError('should never import')\n")
        self.assertIn("checksum mismatch: pod_inventory.py", self.inventory().stderr)
        manifest.unlink()
        self.assertNotEqual(self.inventory().returncode, 0)

    def test_source_builders_remain_available(self):
        for name, builder in [("PodSupervisor", "build_supervisor.build_supervisor"),
                              ("loop-manager", "build_manager.build_manager"),
                              ("project-dns", "build_project_dns.build_project_dns")]:
            with self.subTest(name=name), patch(builder, return_value=self.root / name) as build:
                self.assertEqual(assets.runtime_binary(name), self.root / name)
                build.assert_called_once_with()

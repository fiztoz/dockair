"""Offline regression tests. Run with the Python example's .venv/bin/python -I."""

from contextlib import ExitStack, nullcontext, redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import runpy
import socket
import tempfile
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
RUN_CLIENT = runpy.run_path(str(HERE / "verify-default-socket.py"))["run_client"]
PYTHON_CLIENT = HERE.parent / "testcontainers-python/default_socket.py"
SYSTEM = "/var/run/docker.sock"


class DiscoveryTest(unittest.TestCase):
    @unittest.skipUnless(Path("/System/Volumes/Data/private/tmp").is_dir() and os.geteuid() != 0,
                         "requires an ordinary user on macOS")
    def test_system_alias_uses_socket_identity_across_firmlinks(self):
        verify = RUN_CLIENT.__globals__["verify_endpoint"]
        with tempfile.TemporaryDirectory(dir="/private/tmp") as root, socket.socket(socket.AF_UNIX) as engine:
            folder = Path(root)
            selected = folder / "engine.sock"
            engine.bind(str(selected))
            engine.listen()
            # DockAir retains a hard link to the symlink as the installation receipt.
            receipt = folder / ".dockair-system-socket"
            receipt.symlink_to(Path("/System/Volumes/Data") / selected.relative_to("/"))
            alias = folder / "docker.sock"
            os.link(receipt, alias, follow_symlinks=False)
            self.assertTrue(alias.samefile(selected))
            self.assertNotEqual(alias.resolve(), selected.resolve())
            contacted = []

            def inspect(endpoint, route):
                with socket.socket(socket.AF_UNIX) as client:
                    client.connect(str(endpoint))
                    peer, _ = engine.accept()
                    peer.close()
                contacted.append(endpoint)
                return {"ID": "dockair", "Name": "dockair", "OperatingSystem": "DockAir on macOS"}

            with patch.dict(verify.__globals__, ALIAS=alias, api=inspect):
                expected = selected.lstat()
                self.assertEqual(verify(selected, "system"), (expected.st_dev, expected.st_ino))
                self.assertEqual(contacted, [selected, alias])
                alias.unlink()
                # A root-owned macOS symlink created under umask 077 can be
                # followed by an ordinary client even when readlink is denied.
                alias.symlink_to(selected)
                os.lchmod(alias, 0)
                with self.assertRaises(PermissionError):
                    alias.readlink()
                self.assertTrue(alias.samefile(selected))
                self.assertEqual(verify(selected, "system"), (expected.st_dev, expected.st_ino))
                alias.unlink()
                with socket.socket(socket.AF_UNIX) as foreign:
                    other = folder / "foreign.sock"
                    foreign.bind(str(other))
                    alias.symlink_to(other)
                    with self.assertRaisesRegex(RuntimeError, "points to device/inode"):
                        verify(selected, "system")
                self.assertEqual(contacted, [selected, alias, selected, alias])

    def test_harness_supplies_comparison_value_in_every_mode(self):
        for mode in ("system", "user", "explicit"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as root:
                directory = Path(root)
                target = directory / "private.sock"
                expected = {"system": SYSTEM, "explicit": str(target),
                            "user": str(directory / "python/.docker/run/docker.sock")}[mode]
                observed = {}

                def capture(language, home, path, identity, selection, env, baseline):
                    observed.update(env)

                dirty = {"DOCKER_HOST": "unused", "DOCKER_CONTEXT": "unused", "DOCKER_AUTH_CONFIG": "unused",
                         "TESTCONTAINERS_RYUK_DISABLED": "true", "RYUK_DISABLED": "true", "TC_HOST": "unused"}
                with patch.dict(os.environ, dirty), patch.dict(RUN_CLIENT.__globals__, {
                    "verify_endpoint": lambda *args: 1, "inventory": lambda path: {},
                    "user_alias": lambda *args: nullcontext(), "run_workload": capture,
                }):
                    RUN_CLIENT("python", directory, target, 1, mode)
                self.assertEqual(observed["DOCKAIR_PROBE_EXPECT_SOCKET"], expected)
                inherited = {k: v for k, v in observed.items() if k in dirty}
                self.assertEqual(inherited, {"DOCKER_HOST": f"unix://{target}"} if mode == "explicit" else {})

    def test_python_workload_uses_the_selected_transport_before_start(self):
        class ReachedGuestStart(Exception):
            pass

        for mode in ("system", "user", "explicit", "foreign", "wrong_transport"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as root:
                home = Path(root)
                endpoint = SYSTEM if mode in ("system", "wrong_transport") else str(home / "engine.sock")
                clean = {"HOME": root, "DOCKAIR_PROBE_EXPECT_SOCKET": endpoint, "DOCKAIR_PROBE_MARKER": "probe"}
                if mode in ("explicit", "foreign"):
                    clean["DOCKER_HOST"] = "unix://" + (str(home / "elsewhere.sock") if mode == "foreign" else endpoint)
                if mode == "user":
                    name = "dockair-probe"
                    config = home / ".docker"
                    meta = config / "contexts/meta" / hashlib.sha256(name.encode()).hexdigest()
                    meta.mkdir(parents=True)
                    (config / "config.json").write_text(json.dumps({"currentContext": name}))
                    (meta / "meta.json").write_text(json.dumps({
                        "Name": name, "Metadata": {}, "Endpoints": {"docker": {"Host": "unix://" + endpoint}},
                    }))
                with ExitStack() as mocks:
                    mocks.enter_context(patch.dict(os.environ, clean, clear=True))
                    mocks.enter_context(patch.object(socket.socket, "connect", side_effect=AssertionError("network access")))
                    import docker
                    from docker.transport.unixconn import UnixHTTPAdapter
                    from testcontainers.core.container import DockerContainer

                    output = io.StringIO()
                    original = UnixHTTPAdapter.__init__

                    def foreign_transport(adapter, socket_url, *args, **kwargs):
                        original(adapter, "http+unix://" + str(home / "elsewhere.sock"), *args, **kwargs)

                    # Keep SDK transport construction intact and replace daemon negotiation
                    # and workload startup. The latter must follow the endpoint assertion.
                    mocks.enter_context(patch.object(docker.APIClient, "_retrieve_server_version", return_value="1.45"))
                    mocks.enter_context(patch.object(DockerContainer, "__enter__", side_effect=ReachedGuestStart))
                    mocks.enter_context(redirect_stdout(output))
                    if mode == "wrong_transport":
                        mocks.enter_context(patch.object(UnixHTTPAdapter, "__init__", foreign_transport))
                        with self.assertRaisesRegex(RuntimeError, "unexpected Python workload transport"):
                            runpy.run_path(str(PYTHON_CLIENT))
                    elif mode == "foreign":
                        with self.assertRaisesRegex(RuntimeError, "unexpected Docker configuration"):
                            runpy.run_path(str(PYTHON_CLIENT))
                    else:
                        with self.assertRaises(ReachedGuestStart):
                            runpy.run_path(str(PYTHON_CLIENT))
                        self.assertEqual(output.getvalue().strip(), "DOCKAIR_SOCKET " + endpoint)


if __name__ == "__main__":
    unittest.main()

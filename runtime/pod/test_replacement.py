"""Exercise the journal across a lost supervisor reply and a rejected cutover."""
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import host
import replace_provider as replacement


class ReplacementTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.state = Path(self.tmp.name).resolve()
        self.path = self.state / "generation"
        self.path.mkdir(mode=0o700)
        (self.path / "replacements").mkdir(mode=0o700)
        self.record = {"replacementTopology": "shape", "fingerprint": "old", "images": {},
                       "generation": "a" * 24}
        self.config = {"replacementTopology": "shape", "members": [{"name": "db", "mounts": []}]}
        host.save(self.path / "config.json", self.config)
        self.active = self.record["generation"]

    def view(self):
        return {"members": {"db": {"incarnation": self.active, "state": "running"}}, "retainedIncarnations": []}

    def replace(self, action, config=None):
        def clone(src, file):
            file.write_bytes(b"fixture disk")
            file.chmod(0o600)
        with patch.object(replacement, "clone", clone), patch.object(replacement, "contact", action):
            replacement.replace(self.state, self.path, self.record, config or self.config,
                                {"db": self.path}, {"service:db": "new-digest"}, "next")

    def test_disconnect_after_commit_reconciles_without_second_cutover(self):
        def lost_reply(path, message, timeout=0):
            self.assertEqual(message["op"], "replace")
            self.active = message["incarnation"]
            raise ConnectionResetError()
        with self.assertRaises(ConnectionResetError):
            self.replace(lost_reply)
        recovered = host.load(self.state / "state.json")
        self.assertIn("pending", recovered)
        with patch.object(replacement, "contact", return_value=self.view()):
            replacement.reconcile(self.state, self.path, recovered)
        self.assertEqual(recovered["incarnations"], {"db": self.active})
        self.assertEqual(recovered["fingerprint"], "next")
        self.assertNotIn("pending", recovered)
        self.assertTrue(Path(replacement.staged_member(self.path, recovered, self.active)["rootfs"]).is_file())

    def test_rejected_provider_keeps_old_identity_and_drops_only_unattached_stage(self):
        def rejected(path, message, timeout=0):
            if message["op"] == "replace":
                raise host.SupervisorRejected("candidate rejected")
            return self.view()
        with self.assertRaisesRegex(ValueError, "candidate rejected"):
            self.replace(rejected)
        self.assertEqual(self.record["fingerprint"], "old")
        self.assertEqual(self.record["staged"], {})
        self.assertNotIn("pending", self.record)
        self.assertFalse(list((self.path / "replacements").iterdir()))
        with self.assertRaisesRegex(ValueError, "requires pod down"):
            self.replace(rejected, dict(self.config, replacementTopology="different"))

    def test_incomplete_reply_keeps_the_pending_disk_for_reconciliation(self):
        def interrupted(path, message, timeout=0):
            self.assertEqual(message["op"], "replace")
            raise ValueError("Incomplete or oversized response from pod supervisor")
        with self.assertRaisesRegex(ValueError, "Incomplete"):
            self.replace(interrupted)
        record = host.load(self.state / "state.json")
        token = record["pending"]["incarnation"]
        self.assertEqual(record["fingerprint"], "old")
        self.assertTrue(Path(replacement.staged_member(self.path, record, token)["rootfs"]).is_file())


if __name__ == "__main__":
    unittest.main()

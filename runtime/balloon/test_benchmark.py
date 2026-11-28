"""Regression checks for native benchmark evidence that do not start a VM."""
import io
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

import benchmark as bench
from startup_detail import before_exec_files


class EvidenceTests(unittest.TestCase):
    def test_new_unrelated_worker_is_never_accepted(self):
        with patch.object(bench, "virtual_machines", return_value={3, 17}), \
                patch.object(bench, "usage", return_value=SimpleNamespace(started=123)), \
                patch.object(bench, "disk_workers", return_value=set()):
            with self.assertRaises(RuntimeError):
                bench.attributed_worker({3}, Path("init.ext4"))

    def test_recycled_disk_holder_is_rejected(self):
        with patch.object(bench, "virtual_machines", return_value={17}), \
                patch.object(bench, "usage", side_effect=[SimpleNamespace(started=123), SimpleNamespace(started=124)]), \
                patch.object(bench, "disk_workers", return_value={17}):
            with self.assertRaises(RuntimeError):
                bench.attributed_worker(set(), Path("init.ext4"))

    def test_unconfirmed_exit_retains_private_disks(self):
        with tempfile.TemporaryDirectory() as parent:
            with self.assertRaisesRegex(bench.WorkerExitUnconfirmed, "retained"):
                with bench.private_disks(parent) as disks:
                    (disks / "init.ext4").touch()
                    raise bench.WorkerExitUnconfirmed("worker still running")
            self.assertTrue((disks / "init.ext4").is_file())

    def test_boot_marker_requires_exact_once_and_correct_root_device(self):
        root = "[    0.06] VFS: Mounted root (ext4 filesystem) readonly on device 254:0.\n"
        marker = "dockair diagnostic init-disk 254:0 read-ahead 8192 -> 16 KiB verified\n"
        with tempfile.TemporaryDirectory() as parent:
            boot = Path(parent) / "boot.log"
            boot.write_text(root)
            self.assertIsNone(bench.verify_init_readahead(boot, None))
            boot.write_text(root + marker)
            self.assertEqual(bench.verify_init_readahead(boot, 16)["previousKiB"], 8192)
            for expected, observed in [(16, ""), (None, marker), (16, marker * 2), (16, marker.replace("254:0", "254:1")),
                                       (16, marker.strip() + " failed\n"), (None, "dockair diagnostic init-disk error\n")]:
                with self.subTest(expected=expected, observed=observed), self.assertRaises(RuntimeError):
                    boot.write_text(root + observed)
                    bench.verify_init_readahead(boot, expected)
            with self.assertRaises(ValueError):
                before_exec_files(boot)

    def test_observation_order_and_recovery_are_independent_gates(self):
        idle = {"phase": "idle", "second": 0, "requestedBytes": bench.FULL_BYTES // 2, "guestBalloonBytes": 1024}
        burst = {"phase": "burst", "minimumTargetBytes": idle["requestedBytes"]}
        restored = {"phase": "recovered", "targetBytes": bench.FULL_BYTES, "oom": 0, "oomKill": 0}
        self.assertEqual(bench.validated_stages([idle, burst, restored], "balloon", False, 0)[2], restored)
        for invalid in [[idle, restored, burst], [idle, burst, restored, restored],
                        [idle, burst, {**restored, "oomKill": 1}],
                        [idle, burst, {**restored, "targetBytes": bench.FULL_BYTES // 2}],
                        [{**idle, "guestBalloonBytes": 0}, burst, restored]]:
            with self.subTest(invalid=invalid), self.assertRaises(RuntimeError):
                bench.validated_stages(invalid, "balloon", False, 0)

    def test_half_byte_miss_and_disqualified_recovery_have_distinct_evidence(self):
        goal = 25 << 20
        target = bench.FULL_BYTES // 2
        for reclaimed in (0, 1024):
            rows = [{"phase": "idle", "second": i, "requestedBytes": target, "guestBalloonBytes": reclaimed}
                    for i in range(10)]
            rows += [{"phase": "burst", "minimumTargetBytes": target},
                     {"phase": "recovered", "targetBytes": bench.FULL_BYTES, "oom": 0, "oomKill": 0}]
            footprints = iter([goal] * 5 + [goal + 1] * 5)

            def driver(arguments, **kwargs):
                (Path(arguments[5]) / "boot.log").write_text("guest booted\n")
                return Mock(pid=18, stdout=io.StringIO("".join(json.dumps(row) + "\n" for row in rows)),
                            returncode=0, poll=Mock(return_value=0), wait=Mock(return_value=0))

            def resources(pid):
                return SimpleNamespace(started=123, footprint=next(footprints) if pid == 17 else 4096)

            with self.subTest(reclaimed=reclaimed), tempfile.TemporaryDirectory() as temp, \
                    patch.object(bench.subprocess, "Popen", side_effect=driver), \
                    patch.object(bench, "virtual_machines", return_value=set()), \
                    patch.object(bench, "usage", side_effect=resources), \
                    patch.object(bench, "attributed_worker", return_value=(17, 123)):
                path = Path(temp)
                args = ("balloon", path, path, path, path, path, path, False, False, 9, False, False)
                if reclaimed:
                    result = bench.measure(*args)
                    self.assertEqual(result["idleLastTenMedianBytes"], goal + 0.5)
                    self.assertFalse(result["idleLastTenMedianMeetsGoal"])
                    self.assertTrue(result["workerExitConfirmed"])
                else:
                    with self.assertRaisesRegex(RuntimeError, "confirmed reclaimed guest"):
                        bench.measure(*args)
                    failure = json.loads((path / "balloon-invalid.json").read_text())
                    self.assertFalse(failure["valid"])
                    self.assertEqual(failure["lastIdle"]["guestBalloonBytes"], 0)
                    self.assertTrue((path / failure["trace"]).is_file())

    def test_repeated_windows_use_the_preceding_exit_and_independent_recovery_gates(self):
        mib = 1 << 20
        identity = {"workerPID": 1723, "workerStartAbsoluteTime": 184467}
        reports = [{"phase": "cold", "second": i, "workerPhysicalBytes": 80 * mib, **identity} for i in range(12)]
        release = 1_000_000_000
        for cycle in (1, 2, 3):
            rows = []
            for i in range(12):
                now = release + i * 1_000_000_000
                rows.append({**identity, "phase": "idle", "second": i, "cycle": cycle, "releaseUptimeNs": release,
                             "sampleUptimeNs": now, "hostMonotonicNs": now + 100_000, "secondsSinceRelease": i + 0.0001,
                             "requestedBytes": bench.FULL_BYTES - (0 if i < 2 or cycle == 2 else 80 * mib),
                             "workerPhysicalBytes": 150 * mib, "guestBalloonBytes": 0 if i < 2 or cycle == 2 else 80 * mib})
            release += 20_000_000_000
            reports.extend(rows + [{"phase": "burst", "cycle": cycle, "minimumTargetBytes": min(r["requestedBytes"] for r in rows),
                                    "burstStartUptimeNs": rows[-1]["hostMonotonicNs"] + 100_000},
                                   {"phase": "recovered", "cycle": cycle, "targetBytes": bench.FULL_BYTES, "oom": 0, "oomKill": 0,
                                    "releaseUptimeNs": release, "guestBalloonBytes": 0, "verifiedAllocationBytes": 96 * mib}])
        result = bench.cycle_results(reports, [11, 11, 11])
        self.assertFalse(result["valid"])
        cycles = result["cycles"]
        self.assertEqual([r["valid"] for r in cycles], [True, False, True])
        self.assertEqual(cycles[0]["finalBalloonStableSeconds"], 9)
        self.assertEqual(cycles[1]["idleLastTenMedianBytes"], 150 * mib)
        self.assertEqual(cycles[1]["retention"]["thresholds"]["goal25MiB"]["status"], "right-censored")
        reports[-2]["burstStartUptimeNs"] -= 200_000
        self.assertIn("did not precede", bench.cycle_results(reports, [11, 11, 11])["cycles"][2]["error"])
        reports[-2]["burstStartUptimeNs"] += 200_000
        reports[-3]["workerStartAbsoluteTime"] += 1
        self.assertIn("identity differs", bench.cycle_results(reports, [11, 11, 11])["cycles"][2]["error"])
        reports[-3]["workerStartAbsoluteTime"] -= 1
        reports[-1]["guestBalloonBytes"] = 16 * mib
        self.assertFalse(bench.cycle_results(reports, [11, 11, 11])["cycles"][2]["valid"])


if __name__ == "__main__":
    unittest.main()

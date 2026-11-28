"""Check the fixed-inflation protocol without starting a VM."""

import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import measure


class GuestClock:
    def __init__(self, lose_inflation=False, lose_reserve=False):
        self.seconds = 0.0
        self.balloon_kib = 0
        self.allocations = []
        self.commands = []
        self.lose_inflation = lose_inflation
        self.lose_reserve = lose_reserve

    def monotonic(self):
        return self.seconds

    def sleep(self, duration):
        self.seconds += duration

    def expect(self, phase, command):
        self.seconds += 0.001
        self.commands.append(command)
        if phase == "target":
            target = int(command.split()[1])
            self.balloon_kib = (384 - target) * 1024
            return {"phase": phase, "targetMiB": target}
        if self.lose_inflation and phase.endswith("-idle"):
            self.balloon_kib -= 16
        row = {"phase": phase, "guestAvailableKiB": 350 * 1024, "guestBalloonKiB": self.balloon_kib,
               "guestDirectReclaim": 0, "guestOOMKills": 0}
        if self.lose_reserve and phase == "pre-burst-idle":
            row["guestAvailableKiB"] = 15 * 1024
        if phase in ("hold", "burst"):
            self.allocations.append((phase, self.balloon_kib))
            row.update(burstMiB=96, verified=True)
        elif phase == "release":
            # Exercise the deferred MemAvailable accounting observed natively.
            row.update(verified=True, guestAvailableKiB=310 * 1024)
        return row


class RepeatedCyclesTests(unittest.TestCase):
    def run_protocol(self, guest, preallocate=False):
        args = SimpleNamespace(targets=[64], boot_mib=384, burst_mib=96, reserve_mib=16,
                               cycles=1 if preallocate else 3, cycle_seconds=10, interval=1,
                               inflate_before_first_burst=preallocate)
        cold = {"guestDirectReclaim": 0, "guestOOMKills": 0, "guestBalloonKiB": 0,
                "guestAvailableKiB": 350 * 1024, "elapsedSeconds": 0}
        def record(row):
            return {**row, "workerPhysicalBytes": 120 * measure.MIB, "elapsedSeconds": guest.monotonic()}
        categorized = {"available": True, "categories": {"App-Specific Tag 1": {"dirty": 100 * measure.MIB}}}
        with tempfile.TemporaryDirectory() as folder, patch.object(measure, "time", guest), \
                patch.object(measure, "usage", return_value=SimpleNamespace(started=2)), \
                patch.object(measure, "category_snapshot", return_value=categorized):
            return measure.repeated_cycles(args, guest, record, (1, 2), cold, 40 * measure.MIB, Path(folder))

    def test_recovery_becomes_the_next_verified_allocation(self):
        guest = GuestClock()
        cycles, preallocation = self.run_protocol(guest)
        self.assertIsNone(preallocation)
        self.assertEqual(guest.allocations, [("hold", 0), ("hold", 0), ("hold", 0), ("burst", 0)])
        self.assertEqual([c["cycle"] for c in cycles], [1, 2, 3])
        for c in cycles:
            self.assertGreaterEqual(c["confirmedInflationSeconds"], 10)
            self.assertGreater(c["secondsSinceRelease"], c["confirmedInflationSeconds"] + 1)
            self.assertEqual(c["bestInflatedWindow"]["medianBytes"], 120 * measure.MIB)
            self.assertEqual(c["bestInflatedWindow"]["guestBalloonBytes"], 320 * measure.MIB)
            goal = c["retention"]["thresholds"]["goal25MiB"]
            self.assertEqual(goal["status"], "right-censored")
            self.assertEqual(goal["censoredAtSeconds"], c["secondsSinceRelease"])

    def test_matched_inflation_before_and_after_first_allocation(self):
        guest = GuestClock()
        cycles, preallocation = self.run_protocol(guest, preallocate=True)
        self.assertEqual(guest.allocations, [("hold", 0), ("burst", 0)])
        transitions = [c for c in guest.commands if not c.startswith("sample")]
        self.assertEqual(transitions, ["target 64", "target 384", "hold 96", "release",
                                       "target 64", "target 384", "burst 96"])
        self.assertEqual(preallocation["recovered"], cycles[0]["held"])
        for window in (preallocation, cycles[0]):
            self.assertGreaterEqual(window["confirmedInflationSeconds"], 10)
            self.assertGreaterEqual(window["minimumAvailableKiB"], 16 * 1024)
            self.assertEqual(window["lastInflated"]["guestBalloonKiB"], 320 * 1024)
            self.assertEqual(window["restored"]["guestBalloonKiB"], 0)

    def test_balloon_must_remain_inflated_until_recovery(self):
        with self.assertRaisesRegex(RuntimeError, "Balloon or guest pressure changed"):
            self.run_protocol(GuestClock(lose_inflation=True))

    def test_pre_burst_dwell_stops_if_available_memory_falls_below_reserve(self):
        guest = GuestClock(lose_reserve=True)
        with self.assertRaisesRegex(RuntimeError, "below the selected reserve"):
            self.run_protocol(guest, preallocate=True)
        self.assertEqual(guest.allocations, [])

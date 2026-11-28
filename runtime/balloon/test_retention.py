import unittest

from retention import MIB, best_inflated_window, summarize_retention


class RetentionTests(unittest.TestCase):
    def test_closest_window_requires_fixed_requested_and_actual_inflation(self):
        rows = []

        def append(count, value, balloon, target):
            start = len(rows)
            rows.extend((second, value, balloon, target) for second in range(start, start + count))

        append(10, 15, 0, 384)
        append(10, 20, 279, 384)
        append(5, 22, 279, 105)
        append(5, 22, 277, 105)
        append(5, 22, 277, 107)
        append(10, 45, 272, 112)
        append(10, 40, 270, 114)
        self.assertEqual(best_inflated_window(rows, 384),
                         {"medianBytes": 40, "fromSeconds": 45, "throughSeconds": 54,
                          "guestBalloonBytes": 270, "requestedBytes": 114})
        self.assertIsNone(best_inflated_window(rows[:35], 384))

    def test_fast_transition_records_and_long_gaps_break_windows(self):
        times = [0, 1, 2, 3, 4, 20, 21, 22, 23, 24, 24.1, 24.2, 24.3, 24.4, 24.5]
        self.assertIsNone(best_inflated_window([(t, 100, 300, 84) for t in times], 384))

    def test_transient_dip_and_exact_goal_with_later_rebound(self):
        values = [125] * 10 + [25, 90] + [25] * 10 + [100] * 10
        result = summarize_retention([(1.25 + i, value * MIB) for i, value in enumerate(values)], 40 * MIB)
        goal = result["thresholds"]["goal25MiB"]
        self.assertEqual((goal["firstAtOrBelowSeconds"], goal["sustainedFromSeconds"], goal["confirmedSeconds"]),
                         (11.25, 13.25, 22.25))
        self.assertIsNone(goal["censoredAtSeconds"])
        self.assertEqual(result["lastTenMedianBytes"], 100 * MIB)
        self.assertEqual(result["lowestSampleBytes"], 25 * MIB)

    def test_material_fall_after_baseline_and_censored_absolute_levels(self):
        # Early low samples cannot count as a drop from the subsequently measured baseline.
        values = [80] * 4 + [128] * 6 + [112] * 10
        result = summarize_retention([(i, value * MIB) for i, value in enumerate(values)], 40 * MIB)
        thresholds = result["thresholds"]
        self.assertEqual(result["firstTenMedianBytes"], 128 * MIB)
        self.assertEqual(thresholds["firstMedianMinus16MiB"]["sustainedFromSeconds"], 10)
        self.assertEqual(thresholds["firstMedianMinus16MiB"]["confirmedSeconds"], 19)
        for key in ["coldMedian", "coldPlus8MiB", "goal25MiB"]:
            self.assertEqual(thresholds[key]["status"], "right-censored")
            self.assertIsNone(thresholds[key]["firstAtOrBelowSeconds"])
            self.assertEqual(thresholds[key]["censoredAtSeconds"], 19)

    def test_near_cold_can_precede_exact_cold_and_a_single_dip(self):
        values = [120] * 10 + [90] * 10 + [84] + [90] + [85] * 10
        thresholds = summarize_retention([(i, size * MIB) for i, size in enumerate(values)], 85 * MIB)["thresholds"]
        self.assertEqual(thresholds["coldPlus8MiB"]["sustainedFromSeconds"], 10)
        self.assertEqual(thresholds["coldMedian"]["firstAtOrBelowSeconds"], 20)
        self.assertEqual(thresholds["coldMedian"]["sustainedFromSeconds"], 22)
        self.assertEqual(thresholds["coldMedian"]["confirmedSeconds"], 31)
        self.assertEqual(thresholds["goal25MiB"]["status"], "right-censored")

    def test_timing_gaps_and_short_bursts_do_not_prove_sustained_release(self):
        times = [1, 2, 3, 4, 5, 40, 41, 42, 43, 44, 44.1, 44.2, 44.3, 44.4, 44.5]
        result = summarize_retention([(t, 25 * MIB) for t in times], 24 * MIB)
        goal = result["thresholds"]["goal25MiB"]
        self.assertEqual(result["maxSampleGapSeconds"], 35)
        self.assertEqual(goal["firstAtOrBelowSeconds"], 1)
        self.assertEqual(goal["status"], "right-censored")
        self.assertEqual(goal["censoredAtSeconds"], 44.5)

    def test_rejects_bad_clock_or_missing_measurements(self):
        samples = [(i, 30 * MIB) for i in range(10)]
        for invalid in [samples[:9], samples + [(9, 30 * MIB)], samples + [(float("nan"), 30 * MIB)],
                        samples + [(10, 0)]]:
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                summarize_retention(invalid, 24 * MIB)
        with self.assertRaises(ValueError):
            summarize_retention(samples, float("inf"))


if __name__ == "__main__":
    unittest.main()

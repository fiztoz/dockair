"""Summarize one cycle's post-release, pre-recovery VZ worker footprint."""

import math
from collections import deque
from statistics import median


MIB = 1 << 20
WINDOW = 10
MIN_SPAN_SECONDS = 9
MAX_GAP_SECONDS = 2.5


def best_inflated_window(samples, boot_bytes):
    """Find the lowest ten-sample median while both actual balloon and requested target stay fixed.

    Rows are (seconds since release, worker footprint, actual balloon bytes, requested guest bytes).
    Only positive inflation and a reduced VM allowance qualify. Restrict adjacent samples to the
    interval 0.5–2.5 s so rapid transition records and missing observations break the window.
    """
    window = deque(maxlen=WINDOW)
    previous_state = None
    best = None
    for elapsed, footprint, actual, requested in samples:
        state = (actual, requested)
        if state != previous_state or (window and not 0.5 <= elapsed - window[-1][0] <= MAX_GAP_SECONDS):
            window.clear()
        previous_state = state
        if actual is None or requested is None or actual <= 0 or not 0 < requested < boot_bytes:
            continue
        window.append((elapsed, footprint))
        if len(window) == WINDOW:
            value = median(size for _, size in window)
            if best is None or value < best["medianBytes"]:
                best = {"medianBytes": value, "fromSeconds": window[0][0], "throughSeconds": elapsed,
                        "guestBalloonBytes": actual, "requestedBytes": requested}
    return best


def _first_sustained_crossing(samples, threshold):
    first_hit = None
    streak_start = None
    streak_count = 0
    previous = None
    for elapsed, footprint in samples:
        if previous is not None and elapsed - previous > MAX_GAP_SECONDS:
            streak_count = 0
        previous = elapsed
        if footprint > threshold:
            streak_count = 0
            continue
        if first_hit is None:
            first_hit = elapsed
        if streak_count == 0:
            streak_start = elapsed
        streak_count += 1
        if streak_count >= WINDOW and elapsed - streak_start >= MIN_SPAN_SECONDS:
            return {"thresholdBytes": threshold, "status": "observed", "firstAtOrBelowSeconds": first_hit,
                    "sustainedFromSeconds": streak_start, "confirmedSeconds": elapsed, "censoredAtSeconds": None}
    return {"thresholdBytes": threshold, "status": "right-censored", "firstAtOrBelowSeconds": first_hit,
            "sustainedFromSeconds": None, "confirmedSeconds": None, "censoredAtSeconds": samples[-1][0]}


def summarize_retention(samples, cold_bytes):
    """Use (seconds since observed workload release, worker physical bytes) from the same VM.

    The caller supplies its cold last-ten median and one cycle of one-second idle
    observations, ending before the next allocation or restore. A crossing needs
    at least ten consecutive samples spanning nine seconds, with gaps <=2.5 s.
    Right censoring ends at the final sample. The result measures net changes
    in whole-worker host charges and cannot assign lifetimes to individual pages.
    """
    if not math.isfinite(cold_bytes) or cold_bytes <= 0:
        raise ValueError("Expected a positive cold worker footprint in bytes")
    if len(samples) < WINDOW:
        raise ValueError("Expected at least ten post-release footprint samples")

    previous = None
    max_gap = 0
    for elapsed, footprint in samples:
        if not math.isfinite(elapsed) or elapsed < 0 or (previous is not None and elapsed <= previous):
            raise ValueError("Post-release times must be finite, nonnegative and strictly increasing")
        if type(footprint) is not int or footprint <= 0:
            raise ValueError("Expected physical footprint in positive integer bytes")
        if previous is not None:
            max_gap = max(max_gap, elapsed - previous)
        previous = elapsed

    initial = median(footprint for _, footprint in samples[:WINDOW])
    final = median(footprint for _, footprint in samples[-WINDOW:])
    min_time, minimum = min(samples, key=lambda sample: sample[1])
    return {
        "windowSamples": len(samples),
        "firstObservedSeconds": samples[0][0],
        "lastObservedSeconds": samples[-1][0],
        "maxSampleGapSeconds": max_gap,
        "firstTenMedianBytes": initial,
        "lastTenMedianBytes": final,
        "lowestSampleBytes": minimum,
        "lowestSampleSeconds": min_time,
        "thresholds": {
            "goal25MiB": _first_sustained_crossing(samples, 25 * MIB),
            "coldMedian": _first_sustained_crossing(samples, cold_bytes),
            "coldPlus8MiB": _first_sustained_crossing(samples, cold_bytes + 8 * MIB),
            # Only observations at/after the baseline exists can demonstrate a fall from it.
            "firstMedianMinus16MiB": _first_sustained_crossing(samples[WINDOW - 1:], initial - 16 * MIB),
        },
    }

"""Compare completed published/slim pairs from the 300,300,1800-second private VM benchmark."""

import argparse
import json
from pathlib import Path
from statistics import median


MIB = 1 << 20
BOOT = 384 * MIB
GOAL = 25 * MIB
DURATIONS = (300, 300, 1800)


def require(test, message):
    if not test:
        raise ValueError(message)


def footprint(rows):
    return median(row["workerPhysicalBytes"] for row in rows)


def cycle(rows, native, seconds):
    idle, burst, recovered = rows[:-2], rows[-2], rows[-1]
    require([r["second"] for r in idle if r["phase"] == "idle"] == list(range(seconds + 1))
            and len(idle) == seconds + 1, "Incomplete idle sample sequence")
    require((burst["phase"], recovered["phase"]) == ("burst", "recovered"), "Missing recovery")
    last = idle[-1]
    release = idle[0]["releaseUptimeNs"]
    require(all(r["releaseUptimeNs"] == release and release <= r["sampleUptimeNs"] <= r["hostMonotonicNs"]
                and abs(r["secondsSinceRelease"] - (r["hostMonotonicNs"] - release) / 1e9) < 1e-7 for r in idle),
            "Inconsistent elapsed time since allocation exit")
    require(last["secondsSinceRelease"] >= seconds, "Hold ended early")
    require(last["hostMonotonicNs"] <= burst["burstStartUptimeNs"] < recovered["releaseUptimeNs"],
            "Burst did not follow the final idle sample")
    require(burst["minimumTargetBytes"] == min(r["requestedBytes"] for r in idle), "Burst target mismatch")

    # Independently replay windows of constant actual inflation and requested target.
    best = None
    run = 0
    prev = None
    for index, r in enumerate(idle):
        state = (r["guestBalloonBytes"], r["requestedBytes"])
        if state != prev or not 0.5 <= r["secondsSinceRelease"] - idle[index - 1]["secondsSinceRelease"] <= 2.5:
            run = 0
        run += 1
        prev = state
        if run >= 10 and state[0] > 0 and 0 < state[1] < BOOT:
            tail = idle[index - 9:index + 1]
            value = footprint(tail)
            if best is None or value < best["medianBytes"]:
                best = {"medianBytes": value, "fromSeconds": tail[0]["secondsSinceRelease"],
                        "throughSeconds": r["secondsSinceRelease"], "guestBalloonBytes": state[0],
                        "requestedBytes": state[1]}

    start = footprint(idle[:10])
    end = footprint(idle[-10:])
    qualified = (last["guestBalloonBytes"] > 0 and 0 < last["requestedBytes"] < BOOT
                 and recovered["verifiedAllocationBytes"] == 96 * MIB and recovered["targetBytes"] == BOOT
                 and recovered["guestBalloonBytes"] == recovered["oom"] == recovered["oomKill"] == 0)
    require((end, best, qualified) == (native["idleLastTenMedianBytes"], native["bestInflatedWindow"], native["valid"]),
            "Replayed endpoint, fixed-inflation minimum or recovery disagrees with the native record")
    return {
        "durationSeconds": seconds, "lastSampleSeconds": last["secondsSinceRelease"], "sampleCount": len(idle),
        "firstTenMedianBytes": start, "lastTenMedianBytes": end, "endMinusStartBytes": end - start,
        "endpointAboveGoalBytes": end - GOAL, "minimumBytes": min(r["workerPhysicalBytes"] for r in idle),
        "bestInflatedWindow": best, "recoveryVerified": qualified,
        "preburstBalloonBytes": last["guestBalloonBytes"], "preburstRequestedBytes": last["requestedBytes"],
        "recovery": recovered, "releaseUptimeNs": release,
        "checkpoints": [{"minute": i // 60, "trailingMedianBytes": footprint(idle[i-9:i+1]),
                         "actualBalloonBytes": idle[i]["guestBalloonBytes"]} for i in range(300, seconds + 1, 300)],
    }


def arm(folder, helper):
    doc = json.loads((folder / "summary.json").read_text())
    worker, = doc["results"]
    require(worker["workerExitConfirmed"] and worker["workerAttribution"] == "private disk"
            and worker["mode"] == "balloon" and worker["cycleIdleSeconds"] == list(DURATIONS)
            and not worker["steadyHeadroom"] and not worker["compactRequested"]
            and worker["initDiskReadAhead"]["verifiedKiB"] == 16, "Wrong policy or unconfirmed worker exit")
    pid, born = worker["workerPID"], worker["workerStartAbsoluteTime"]
    raw = [json.loads(line) for line in (folder / "balloon.jsonl").read_text().splitlines()]
    recorded = [r for r in raw if r["phase"] in {"cold", "idle"}]
    require(all((r["workerPID"], r["workerStartAbsoluteTime"], r["workerAttribution"]) == (pid, born, "private disk")
                and r["workerPhysicalBytes"] > 0 for r in recorded), "Worker identity or footprint changed unexpectedly")
    require(all(a["hostMonotonicNs"] < b["hostMonotonicNs"] for a, b in zip(recorded, recorded[1:])),
            "Host sample times are out of order")
    cold = raw[:12]
    require([(r["phase"], r["second"]) for r in cold] == [("cold", i) for i in range(12)], "Missing cold baseline")
    baseline = footprint(cold[-10:])
    require(baseline == worker["coldLastTenMedianBytes"], "Cold median disagrees with native report")
    cycles = []
    pos = len(cold)
    for i, seconds in enumerate(DURATIONS):
        count = seconds + 3  # inclusive idle observations, burst, recovery
        rows = raw[pos:pos + count]
        require(len(rows) == count and all(r.get("cycle") == i + 1 for r in rows), "Cycle order mismatch")
        result = cycle(rows, worker["cycles"][i], seconds)
        if cycles:
            require(result["releaseUptimeNs"] == cycles[-1]["recovery"]["releaseUptimeNs"], "Different allocation history")
        cycles.append(result)
        pos += count
    require([r["phase"] for r in raw[pos:]] in ([], ["balloon-device"]), "Unexpected tail after final recovery")
    final = cycles[-1]
    return {"helper": helper, "source": folder.name, "workerPID": pid, "workerStartAbsoluteTime": born,
            "firstColdSampleNs": cold[0]["hostMonotonicNs"], "finalReleaseNs": final["recovery"]["releaseUptimeNs"],
            "coldMedianBytes": baseline, "endAboveColdBytes": final["lastTenMedianBytes"] - baseline,
            "allRecoveriesVerified": all(c["recoveryVerified"] for c in cycles),
            "bootPressureMessages": worker["bootPressureMessages"], "cycles": cycles,
            "kernelSHA256": doc["kernelSHA256"], "runtimeSHA256": doc["runtimeSHA256"],
            "initArchiveSHA256": doc["initArchiveSHA256"]}


def pair(published, slim):
    p, s = (a["cycles"][-1] for a in (published, slim))
    return {"published": published["source"], "slim": slim["source"],
            "slimMinusPublishedStartBytes": s["firstTenMedianBytes"] - p["firstTenMedianBytes"],
            "slimMinusPublishedEndBytes": s["lastTenMedianBytes"] - p["lastTenMedianBytes"],
            "slimMinusPublishedChangeBytes": s["endMinusStartBytes"] - p["endMinusStartBytes"],
            "bothFinalRecoveriesVerified": p["recoveryVerified"] and s["recoveryVerified"]}


def compare(fresh, historical):
    require(len(fresh) >= 2 and len(fresh) % 2 == 0, "Supply complete published/slim pairs in launch order")
    arms = [arm(folder, ("published", "slim")[i % 2]) for i, folder in enumerate(fresh)]
    prior = [arm(folder, helper) for folder, helper in zip(historical, ("published", "slim"))]
    ordered = prior + arms
    require(len({(a["workerPID"], a["workerStartAbsoluteTime"]) for a in ordered}) == len(ordered),
            "A worker appears more than once")
    require(all(a["finalReleaseNs"] < b["firstColdSampleNs"] for a, b in zip(ordered, ordered[1:])),
            "Worker traces overlap or paths are out of launch order")
    for key in ("kernelSHA256", "runtimeSHA256"):
        require(len({a[key] for a in ordered}) == 1, f"Different {key} across workers")
    images = {helper: {a["initArchiveSHA256"] for a in ordered if a["helper"] == helper} for helper in ("published", "slim")}
    require(all(len(hashes) == 1 for hashes in images.values()) and images["published"] != images["slim"],
            "Each helper must use its own consistent guest archive")
    pairs = [pair(a, b) for a, b in zip(arms[::2], arms[1::2])]
    ranges = {}
    for helper in ("published", "slim"):
        values = [a["cycles"][-1]["lastTenMedianBytes"] for a in arms if a["helper"] == helper]
        ranges[helper] = [min(values), max(values)]
    return {"unit": "bytes", "goalBytes": GOAL, "fresh": arms, "freshPairs": pairs, "freshEndpointRanges": ranges,
            "historical": prior, "historicalPair": pair(*prior) if prior else None}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fresh", nargs="+", type=Path, help="Fresh run directories, published then slim in each pair")
    parser.add_argument("--historical", nargs=2, type=Path, default=[], metavar=("PUBLISHED", "SLIM"),
                        help="Earlier pair measured on the same host boot")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    try:
        report = compare(args.fresh, args.historical)
    except (ValueError, KeyError, OSError) as error:
        parser.exit(1, f"Comparison failed: {error}\n")
    args.output.write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
    main()

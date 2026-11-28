#!/usr/bin/env python3
"""Measure one bare Linux VM across cold, allocation, balloon and recovery stages on macOS."""
import argparse
import hashlib
import json
import platform
import queue
import statistics
import subprocess
import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from benchmark import APPLE, attributed_worker, confirm_worker_exit, private_disks, stop_driver, usage, virtual_machines
from retention import best_inflated_window, summarize_retention

MIB = 1 << 20


def category_snapshot(pid, stage, out):
    path = out / f"{stage}-footprint.json"
    result = subprocess.run(
        ["/usr/bin/footprint", "-p", str(pid), "-f", "bytes", "--wired", "--swapped", "-j", str(path)],
        text=True, capture_output=True, timeout=15,
    )
    if result.returncode:
        return {"available": False, "error": result.stderr.strip()[:600], "exitCode": result.returncode}
    data = json.loads(path.read_text())
    if data.get("bytes per unit") != 1 or len(data["processes"]) != 1 or data["processes"][0]["pid"] != pid:
        raise ValueError("footprint report is not for the attributed VZ process in bytes")
    proc = data["processes"][0]
    categories = proc["categories"]
    # 'swapped' is a subset of 'dirty' in footprint's report.
    largest = sorted(categories, key=lambda name: categories[name]["dirty"], reverse=True)[:5]
    selected = dict.fromkeys(largest + ["Malloc Large", "App-Specific Tag 1"])
    return {"available": True, "processBytes": proc["footprint"],
            "categories": {name: categories[name] for name in selected if name in categories}}


class Guest:
    def __init__(self, process, transcript):
        self.process = process
        self.messages = queue.Queue()
        self.transcript = transcript
        self.reader = threading.Thread(target=self.receive, daemon=True)
        self.reader.start()

    def receive(self):
        try:
            for line in self.process.stdout:
                print(line, end="", file=self.transcript, flush=True)
                if line.startswith("{"):
                    self.messages.put(json.loads(line))
        except (OSError, ValueError) as error:
            self.messages.put(error)
        finally:
            self.messages.put(None)

    def expect(self, phase, command=None, timeout=40):
        if command:
            self.process.stdin.write(command + "\n")
            self.process.stdin.flush()
        try:
            row = self.messages.get(timeout=timeout)
        except queue.Empty:
            raise TimeoutError(f"No guest/launcher response for {command or phase}")
        if not isinstance(row, dict) or row.get("phase") != phase:
            raise RuntimeError(f"Expected {phase} for {command}; got {row}")
        return row


def repeated_cycles(args, guest, record, identity, cold, cold_median, out):
    target = args.targets[0]
    actual_kib = (args.boot_mib - target) * 1024
    results = []
    current_window = []

    def observed(name, command=None):
        row = record(guest.expect(name, command or "sample " + name))
        if name == "release" or (name.startswith("cycle-") and not name.endswith("-restored")):
            current_window.append((row["elapsedSeconds"], row["workerPhysicalBytes"]))
        return row

    def allocation(command):
        row = observed(command, f"{command} {args.burst_mib}")
        if row.get("verified") is not True or row.get("burstMiB") != args.burst_mib or row["guestBalloonKiB"]:
            raise RuntimeError("Expected a verified allocation with the complete guest allowance restored")
        return row

    def set_target(mib):
        if observed("target", f"target {mib}")["targetMiB"] != mib:
            raise RuntimeError("Launcher did not acknowledge the selected balloon target")

    def await_balloon(name, kib):
        deadline = time.monotonic() + 40
        while True:
            row = observed(name)
            if row["guestOOMKills"] or row["guestDirectReclaim"] != cold["guestDirectReclaim"]:
                raise RuntimeError("Guest encountered memory pressure while changing the balloon")
            if row["guestBalloonKiB"] == kib:
                return row
            if time.monotonic() >= deadline:
                raise RuntimeError(f"Linux balloon failed to reach {kib} KiB")
            time.sleep(0.25)

    def snapshot(name, anchor):
        details = category_snapshot(identity[0], name, out)
        if not details["available"] or "App-Specific Tag 1" not in details["categories"]:
            raise RuntimeError("Missing worker's tagged host footprint measurement")
        if usage(identity[0]).started != identity[1]:
            raise RuntimeError("Worker identity changed while acquiring footprint categories")
        return {"sampleElapsedSeconds": anchor["elapsedSeconds"], **details}

    def dwell(label, origin):
        def check_inflated(row):
            if row["guestBalloonKiB"] != actual_kib or row["guestOOMKills"] or (
                row["guestDirectReclaim"] != cold["guestDirectReclaim"]
            ):
                raise RuntimeError("Balloon or guest pressure changed during the fixed idle window")
            if args.inflate_before_first_burst and row["guestAvailableKiB"] < args.reserve_mib * 1024:
                raise RuntimeError("Guest fell below the selected reserve during matched inflation")

        # Linux can defer its available-memory accounting past munmap's return.
        # Keep sampling with a zero balloon until sufficient reserve is visible.
        free = origin
        deadline = time.monotonic() + 30
        while free["guestAvailableKiB"] - actual_kib < args.reserve_mib * 1024:
            if time.monotonic() >= deadline:
                raise RuntimeError("Requested balloon would exhaust the guest reserve")
            time.sleep(args.interval)
            free = observed(f"{label}-released")
        set_target(target)
        first = await_balloon(f"{label}-inflating", actual_kib)
        check_inflated(first)
        first_time = first["elapsedSeconds"]
        rows = [first]
        snapshots = {"start": snapshot(f"{label}-start", first)}
        # Sample at real-clock intervals. Time spent collecting the category
        # snapshots counts toward the soak and is visible in the timestamps.
        next_tick = time.monotonic() + args.interval
        while rows[-1]["elapsedSeconds"] - first_time < args.cycle_seconds:
            time.sleep(max(0, next_tick - time.monotonic()))
            row = observed(f"{label}-idle")
            check_inflated(row)
            rows.append(row)
            if row["elapsedSeconds"] - first_time >= args.cycle_seconds / 2 and "middle" not in snapshots:
                snapshots["middle"] = snapshot(f"{label}-middle", row)
            next_tick = max(next_tick + args.interval, time.monotonic())
        last = rows[-1]
        snapshots["end"] = snapshot(f"{label}-end", last)
        min_available = min(r["guestAvailableKiB"] for r in rows)
        set_target(args.boot_mib)
        restored = await_balloon(f"{label}-restored", 0)
        footprints = [r["workerPhysicalBytes"] for r in rows]
        qualified = best_inflated_window(
            [(r["elapsedSeconds"] - origin["elapsedSeconds"], r["workerPhysicalBytes"], r["guestBalloonKiB"] * 1024,
              target * MIB) for r in rows], args.boot_mib * MIB)
        return {"firstInflated": first, "lastInflated": last, "restored": restored, "idleSamples": len(rows),
                "confirmedInflationSeconds": last["elapsedSeconds"] - first_time, "minimumAvailableKiB": min_available,
                "minimumBytes": min(footprints), "lastTenMedianBytes": statistics.median(footprints[-10:]),
                "bestInflatedWindow": qualified, "snapshots": snapshots}

    preallocation = None
    if args.inflate_before_first_burst:
        if cold["guestBalloonKiB"] or cold["guestOOMKills"]:
            raise RuntimeError("Expected an untouched guest and empty balloon before the first workload allocation")
        preallocation = dwell("pre-burst", cold)
    held = allocation("hold")
    if preallocation:
        if held["guestOOMKills"] or held["guestDirectReclaim"] != cold["guestDirectReclaim"]:
            raise RuntimeError("Guest encountered pressure recovering the first allocation")
        preallocation["recovered"] = held
        (out / "preallocation.json").write_text(json.dumps(preallocation, indent=2) + "\n")
    for index in range(1, args.cycles + 1):
        current_window.clear()
        release = observed("release", "release")
        if release.get("verified") is not True or release["guestBalloonKiB"] != 0:
            raise RuntimeError("Missing verified release while balloon was empty")
        result = dwell(f"cycle-{index}", release)
        recovered = allocation("hold" if index < args.cycles else "burst")
        if recovered["guestOOMKills"] or recovered["guestDirectReclaim"] != cold["guestDirectReclaim"]:
            raise RuntimeError("Guest encountered memory pressure during recovery")
        released_at = release["elapsedSeconds"]
        result.update({"cycle": index, "held": held, "released": release, "recovered": recovered,
                       "secondsSinceRelease": result["lastInflated"]["elapsedSeconds"] - released_at,
                       "retention": summarize_retention([(t - released_at, b) for t, b in current_window], cold_median)})
        results.append(result)
        (out / "cycles.json").write_text(json.dumps(results, indent=2) + "\n")
        print(f"cycle {index}: {result['lastTenMedianBytes'] / MIB:.2f} MiB tail median after "
              f"{result['confirmedInflationSeconds']:.1f}s confirmed inflation; verified {args.burst_mib} MiB recovery",
              flush=True)
        held = recovered
    return results, preallocation


def measure(args, work, out):
    witness = work / "witness.raw"
    with witness.open("xb") as handle:
        handle.truncate(MIB)
    if args.workload_devices:
        with (work / "workload.raw").open("xb") as handle:
            handle.truncate(512 * MIB)
    before = virtual_machines()
    start = time.monotonic()
    identity = None
    stages = {}
    working_set = {}
    cycles = None
    preallocation = None
    with (out / "samples.jsonl").open("x") as samples, (out / "guest.log").open("x") as transcript, \
            (out / "launcher.log").open("x") as stderr:
        command = [str(args.launcher), str(args.kernel), str(args.initramfs), str(work), str(args.boot_mib)]
        if args.workload_devices:
            command.append("--workload-devices")
        command.extend(args.kernel_arg)
        process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=stderr,
                                   text=True, bufsize=1)
        guest = None

        def record(row):
            worker = usage(identity[0])
            if worker.started != identity[1]:
                raise RuntimeError("VZ worker was replaced during measurement")
            sample = {**row, "elapsedSeconds": time.monotonic() - start,
                      "workerPID": identity[0], "workerPhysicalBytes": worker.footprint,
                      "workerResidentBytes": worker.resident, "workerWiredBytes": worker.wired,
                      "driverPhysicalBytes": usage(process.pid).footprint}
            print(json.dumps(sample), file=samples, flush=True)
            return sample

        def stage(name, samples_count=None):
            rows = []
            for index in range(samples_count or args.samples):
                if index:
                    time.sleep(args.interval)
                rows.append(record(guest.expect(name, "sample " + name)))
            tail = [row["workerPhysicalBytes"] for row in rows[-10:]]
            total_tail = [row["workerPhysicalBytes"] + row["driverPhysicalBytes"] for row in rows[-10:]]
            stages[name] = {"samples": len(rows), "lastTenMedianBytes": int(statistics.median(tail)),
                            "lastTenMinBytes": min(tail), "lastTenMaxBytes": max(tail),
                            "lastTenMedianWorkerPlusDriverBytes": int(statistics.median(total_tail)),
                            "last": rows[-1], "footprint": category_snapshot(identity[0], name, out)}
            (out / "stages.json").write_text(json.dumps(stages, indent=2) + "\n")
            print(name, "median", round(statistics.median(tail) / MIB, 2), "MiB", flush=True)
            return rows[-1]

        try:
            guest = Guest(process, transcript)
            ready = guest.expect("ready")
            if ready.get("guestUserspaceProcesses") != 1 or ready.get("guestPID") != 1:
                raise RuntimeError("The diagnostic guest must have a single userspace process running as PID 1")
            identity = attributed_worker(before, witness)
            record(ready)
            cold = stage("cold")
            initial_oom = cold["guestOOMKills"]
            stop_reason = None
            if args.cycles:
                if args.inflate_before_first_burst and not stages["cold"]["footprint"]["available"]:
                    raise RuntimeError("Missing untouched worker footprint categories")
                cycles, preallocation = repeated_cycles(
                    args, guest, record, identity, cold, stages["cold"]["lastTenMedianBytes"], out
                )
            elif not args.cold_only:
                hold = record(guest.expect("hold", f"hold {args.burst_mib}"))
                if hold.get("verified") is not True or hold.get("burstMiB") != args.burst_mib:
                    raise RuntimeError("Unverified held allocation")
                stage("held")
                release = record(guest.expect("release", "release"))
                if release.get("verified") is not True:
                    raise RuntimeError("Guest did not verify releasing the held allocation")
                if args.track_working_set:
                    held = release.get("workingSetBeforeUnmap")
                    if not held or held["trackedPages"] * release["guestPageSize"] != args.burst_mib * MIB or held["trackedOfflinePages"]:
                        raise RuntimeError("Expected a present, distinct physical frame for every held page")
                    working_set["beforeUnmap"] = held
                last = stage("warm")
                initial_reclaim = last["guestDirectReclaim"]
                for target in args.targets:
                    outstanding = max(0, (args.boot_mib - target) * 1024 - last["guestBalloonKiB"])
                    if last["guestAvailableKiB"] - outstanding < args.reserve_mib * 1024:
                        stop_reason = f"target {target} MiB would leave less than {args.reserve_mib} MiB available"
                        break
                    if record(guest.expect("target", f"target {target}")).get("targetMiB") != target:
                        raise RuntimeError("Launcher did not confirm requested balloon target")
                    last = stage(f"target-{target}")
                    if last["guestOOMKills"] != initial_oom:
                        raise RuntimeError("Guest OOM during diagnostic balloon staircase")
                    if last["guestDirectReclaim"] > initial_reclaim:
                        stop_reason = f"guest direct reclaim at {target} MiB"
                        break
                # VZ's footprint can move after Linux finishes updating balloon pages.
                # Hold the last setting when no pressure was seen; sample again on the same PID.
                if args.soak_samples and last["guestBalloonKiB"] and last["guestDirectReclaim"] == initial_reclaim:
                    stage("idle-soak", args.soak_samples)
                if args.track_working_set:
                    row = record(guest.expect("tracked-soak", "sample tracked-soak"))
                    working_set["beforeRestore"] = row["workingSet"]
                    balloon_pages = row["guestBalloonKiB"] * 1024 // row["guestPageSize"]
                    working_set["balloonPages"] = balloon_pages
                    working_set["offlineDeltaMatchesBalloon"] = (
                        balloon_pages > 0
                        and row["workingSet"]["globalOfflinePages"] - held["globalOfflinePages"] == balloon_pages)
                if record(guest.expect("target", f"target {args.boot_mib}")).get("targetMiB") != args.boot_mib:
                    raise RuntimeError("Launcher did not restore the full target")
                deadline = time.monotonic() + 15
                while record(guest.expect("restore", "sample restore"))["guestBalloonKiB"] != 0:
                    if time.monotonic() > deadline:
                        raise RuntimeError("Restored target but Linux still holds balloon pages")
                    time.sleep(0.2)
                if args.track_working_set:
                    row = record(guest.expect("tracked-restore", "sample tracked-restore"))
                    working_set["afterRestore"] = row["workingSet"]
                    working_set["offlineReturnedToBaseline"] = (
                        row["guestBalloonKiB"] == 0
                        and row["workingSet"]["globalOfflinePages"] == held["globalOfflinePages"]
                        and row["workingSet"]["trackedOfflinePages"] == 0)
                burst = record(guest.expect("burst", f"burst {args.burst_mib}"))
                if burst.get("verified") is not True or burst.get("burstMiB") != args.burst_mib:
                    raise RuntimeError("Unverified recovery allocation")
                last = stage("recovered")
                if last["guestOOMKills"] != initial_oom or initial_oom != 0:
                    raise RuntimeError("Guest reported an OOM kill")
            process.stdin.write("stop\n")
            process.stdin.flush()
            if process.wait(timeout=15) != 0:
                raise RuntimeError(f"Launcher exited with status {process.returncode}")
        finally:
            try:
                stop_driver(process)
            finally:
                if guest:
                    guest.reader.join(timeout=5)
                confirm_worker_exit(identity, before, witness)
    return {"workerPID": identity[0], "workerStartAbsoluteTime": identity[1], "attribution": "private witness disk",
            "workerExitConfirmed": True, "stages": stages, "staircaseStopped": stop_reason,
            "workingSet": working_set or None, "cycles": cycles, "preallocation": preallocation}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--launcher", type=Path, required=True)
    parser.add_argument("--kernel", type=Path, default=APPLE / "kernels/default.kernel-arm64")
    parser.add_argument("--initramfs", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True, help="new empty evidence directory")
    parser.add_argument("--boot-mib", type=int, default=384)
    parser.add_argument("--burst-mib", type=int, default=96)
    parser.add_argument("--targets", default="320,256,192,128,96,64")
    parser.add_argument("--reserve-mib", type=int, default=16)
    parser.add_argument("--samples", type=int, default=12, help="at least ten at every stage")
    parser.add_argument("--soak-samples", type=int, default=0, help="extra samples on last pressure-free balloon target")
    parser.add_argument("--interval", type=float, default=1)
    parser.add_argument("--cycles", type=int, default=0,
                        help="repeat allocation, fixed balloon dwell and verified recovery using a single target")
    parser.add_argument("--cycle-seconds", type=int, default=180,
                        help="hold each cycle for this many seconds after Linux confirms actual inflation")
    parser.add_argument("--inflate-before-first-burst", action="store_true",
                        help="add a matched fixed-inflation dwell before the first verified allocation in cycle mode")
    parser.add_argument("--cold-only", action="store_true")
    parser.add_argument("--workload-devices", action="store_true",
                        help="add entropy, vsock, empty virtiofs and a second private block device")
    parser.add_argument("--track-working-set", action="store_true",
                        help="record aggregate balloon overlap using the instrumented initramfs")
    parser.add_argument("--kernel-arg", action="append", default=[])
    args = parser.parse_args()
    if args.track_working_set and args.cold_only:
        parser.error("Working-set tracking requires the allocation and balloon stages")
    args.targets = [int(v) for v in args.targets.split(",") if v]
    if args.inflate_before_first_burst and not args.cycles:
        parser.error("--inflate-before-first-burst requires --cycles")
    if args.cycles < 0 or (args.cycles and (len(args.targets) != 1 or args.cold_only or args.track_working_set
            or args.soak_samples or args.cycle_seconds < max(10, 10 * args.interval))):
        parser.error("Repeated cycles need a single target, at least 10 idle samples and an uninstrumented warm guest")
    if args.samples < 10 or (args.soak_samples and args.soak_samples < 10) or not 0 < args.interval <= 60 or min(args.reserve_mib, args.burst_mib, args.boot_mib) <= 0:
        parser.error("Use >=10 samples, a positive interval <=60, and positive sizes")
    if not args.cold_only and (args.targets != sorted(set(args.targets), reverse=True)
            or any(t <= 0 or t >= args.boot_mib for t in args.targets)):
        parser.error("Targets must be unique, descending, and between zero and boot size")
    out = args.output.resolve()
    out.mkdir(parents=True)
    args.launcher = args.launcher.resolve(strict=True)
    args.kernel = args.kernel.resolve(strict=True)
    args.initramfs = args.initramfs.resolve(strict=True)
    with private_disks(out) as private:
        summary = measure(args, private, out)
    summary.update({"host": platform.platform(), "kernel": str(args.kernel), "bootMiB": args.boot_mib,
                    "kernelSHA256": hashlib.sha256(args.kernel.read_bytes()).hexdigest(),
                    "initramfsSHA256": hashlib.sha256(args.initramfs.read_bytes()).hexdigest(),
                    "launcherSHA256": hashlib.sha256(args.launcher.read_bytes()).hexdigest(),
                    "kernelArgs": args.kernel_arg, "workloadDevices": args.workload_devices,
                    "reserveMiB": args.reserve_mib, "targetsMiB": args.targets,
                    "sampleIntervalSeconds": args.interval, "soakSamples": args.soak_samples, "coldOnly": args.cold_only,
                    "cycleSeconds": args.cycle_seconds if args.cycles else None,
                    "verifiedRecoveryMiB": None if args.cold_only else args.burst_mib})
    (out / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")


if __name__ == "__main__":
    main()

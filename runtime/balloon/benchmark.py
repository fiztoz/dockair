#!/usr/bin/env python3
"""Run one stock and one balloon VM in sequence using private disk images."""
import argparse
from contextlib import contextmanager
import ctypes
import hashlib
import json
import os
import queue
import re
import shutil
import statistics
import subprocess
import tarfile
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
APPLE = Path.home() / "Library/Application Support/com.apple.container"
LIBPROC = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
FULL_BYTES = 384 << 20  # 256 MiB workload and the pinned SDK's 128 MiB guest reserve.


def virtual_machines():
    count = LIBPROC.proc_listallpids(None, 0)
    if count <= 0:
        raise OSError("Cannot enumerate VZ workers")
    pids = (ctypes.c_int * (count + 256))()
    used = LIBPROC.proc_listallpids(pids, ctypes.sizeof(pids))
    if used <= 0 or used >= len(pids):
        raise OSError("Incomplete process inventory")
    found = set()
    for pid in pids[:used]:
        path = ctypes.create_string_buffer(4096)
        if LIBPROC.proc_pidpath(pid, path, len(path)) > 0:
            if os.path.basename(path.value) == b"com.apple.Virtualization.VirtualMachine":
                found.add(pid)
    return found


class Usage(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [
        (key, ctypes.c_uint64) for key in
        ("user", "system", "wakeups", "interrupts", "pageins", "wired", "resident",
         "footprint", "started", "exited")
    ]


def usage(pid):
    result = Usage()
    if LIBPROC.proc_pid_rusage(pid, 0, ctypes.byref(result)) or not result.started or not result.footprint:
        raise OSError(f"Cannot read physical footprint and start time of PID {pid}")
    return result


def disk_workers(candidates, witness):
    if not candidates or not witness.exists():
        return set()
    result = subprocess.run(
        ["/usr/sbin/lsof", "-nP", "-a", "-p", ",".join(map(str, sorted(candidates))), "-Fp", "--", str(witness)],
        capture_output=True, text=True, timeout=5,
    )
    if result.returncode not in (0, 1) or (result.returncode and result.stderr.strip()):
        raise RuntimeError(f"Cannot inspect private disk holders: {result.stderr.strip()}")
    return {int(line[1:]) for line in result.stdout.splitlines() if line.startswith("p")} & candidates


def attributed_worker(baseline, witness):
    candidates = {}
    for pid in virtual_machines() - baseline:
        try:
            candidates[pid] = usage(pid).started
        except OSError:
            continue
    holders = disk_workers(candidates.keys(), witness)
    if len(holders) != 1:
        raise RuntimeError(f"Expected one new VZ worker holding the private disk {witness.name}, found {holders}")
    pid, = holders
    if candidates[pid] != usage(pid).started:
        raise RuntimeError("The private disk holder changed identity during attribution")
    return pid, candidates[pid]


class WorkerExitUnconfirmed(RuntimeError):
    pass


def confirm_worker_exit(identity, baseline, disk):
    deadline = time.monotonic() + 10
    try:
        while time.monotonic() < deadline:
            if identity is None:
                # The driver can fail before the first report identifies its worker.
                if not disk_workers(virtual_machines() - baseline, disk):
                    return
            else:
                pid, started = identity
                if pid not in virtual_machines():
                    return
                try:
                    if usage(pid).started != started:
                        return
                except OSError:
                    if pid not in virtual_machines():
                        return
                    # A terminating process can temporarily stop reporting rusage.
            time.sleep(0.1)
    except (OSError, RuntimeError, subprocess.TimeoutExpired) as error:
        raise WorkerExitUnconfirmed("Unable to confirm VZ worker exit") from error
    raise WorkerExitUnconfirmed(f"VZ worker still owns the benchmark VM ({identity})")


@contextmanager
def private_disks(parent):
    path = Path(tempfile.mkdtemp(prefix="disks.", dir=parent))
    remove = True
    try:
        yield path
    except WorkerExitUnconfirmed as error:
        remove = False
        raise WorkerExitUnconfirmed(f"{error}. Private disks retained at {path}") from error
    finally:
        if remove:
            shutil.rmtree(path)


def stop_driver(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired as error:
                raise WorkerExitUnconfirmed("Benchmark driver did not exit after termination") from error


def checked(data, descriptor):
    if "sha256:" + hashlib.sha256(data).hexdigest() != descriptor["digest"]:
        raise ValueError("OCI content digest mismatch")
    return data


def file_digest(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def layers(init_archive, work):
    def name(desc):
        if not re.fullmatch(r"sha256:[0-9a-f]{64}", desc["digest"]):
            raise ValueError("Expected a SHA-256 OCI descriptor")
        return desc["digest"].split(":")[1]

    with tarfile.open(init_archive) as archive:
        def read(desc):
            return checked(archive.extractfile("blobs/sha256/" + name(desc)).read(), desc)
        manifest_desc, = json.load(archive.extractfile("index.json"))["manifests"]
        layer_desc, = json.loads(read(manifest_desc))["layers"]
        init_layer = work / "init.tar.gz"
        init_layer.write_bytes(read(layer_desc))

    desc = json.loads((APPLE / "state.json").read_bytes())["docker.io/library/alpine:3.22"]
    blobs = APPLE / "content/blobs/sha256"
    index = json.loads(checked((blobs / name(desc)).read_bytes(), desc))
    manifest, = [m for m in index["manifests"] if m.get("platform", {}).get("os") == "linux"
                 and m["platform"]["architecture"] == "arm64"]
    alpine, = json.loads(checked((blobs / name(manifest)).read_bytes(), manifest))["layers"]
    workload_layer = work / "alpine.tar.gz"
    workload_layer.write_bytes(checked((blobs / name(alpine)).read_bytes(), alpine))
    return init_layer, workload_layer


def capture_regions(worker, path):
    with path.with_suffix(".txt").open("x") as summary:
        subprocess.run(["/usr/bin/footprint", "-p", str(worker), "-f", "bytes", "--swapped", "--wired",
                        "-j", str(path.with_suffix(".json"))], stdout=summary, check=True, timeout=5)
    details = json.loads(path.with_suffix(".json").read_text())
    if details.get("bytes per unit") != 1 or [p["pid"] for p in details["processes"]] != [worker]:
        raise ValueError("Footprint categories did not identify the sampled VZ worker in bytes")


def verify_init_readahead(boot_log, expected):
    pattern = re.compile(r"dockair diagnostic init-disk (\d+:\d+) read-ahead (\d+) -> (\d+) KiB verified")
    mount = re.compile(r"VFS: Mounted root \(ext4 filesystem\) readonly on device (\d+:\d+)\.")
    markers = []
    root_devices = set()
    if not boot_log.stat().st_size:
        raise RuntimeError("Empty guest boot log")
    with boot_log.open(errors="replace") as source:
        for line in source:
            if "dockair diagnostic" in line:
                markers.append(line.strip())
            elif line.startswith("[") and "VFS: Mounted root" in line:
                device = mount.search(line)
                if device:
                    root_devices.add(device[1])
    if not markers and expected is None:
        return None
    match = pattern.fullmatch(markers[0]) if len(markers) == 1 else None
    if expected is None or not match or int(match[3]) != expected:
        raise RuntimeError("Guest init disk read-ahead boot evidence did not match the selected benchmark setting")
    if root_devices and root_devices != {match[1]}:
        raise RuntimeError("Read-ahead marker disagrees with the kernel's mounted root device")
    return {"guestDevice": match[1], "previousKiB": int(match[2]), "verifiedKiB": int(match[3]),
            "bootMarker": match[0]}


def boot_pressure_messages(boot_log):
    counts = {"kernelPageAllocationFailures": 0, "kernelOOMMessages": 0, "vminitdThresholdWarnings": 0}
    with boot_log.open(errors="replace") as source:
        for line in source:
            if line.startswith("["):
                if "page allocation failure:" in line:
                    counts["kernelPageAllocationFailures"] += 1
                if re.search(r"invoked oom-killer|oom-kill:|out of memory: killed process", line, re.I):
                    counts["kernelOOMMessages"] += 1
            elif "warning vminitd:" in line and "vminitd memory threshold exceeded" in line:
                counts["vminitdThresholdWarnings"] += 1
    return counts


def validated_stages(reports, mode, prewarm, idle_seconds):
    cold_count = 12 if prewarm else 0
    expected = ([("cold", i) for i in range(cold_count)] +
                [("idle", i) for i in range(idle_seconds + 1)] + [("burst", None), ("recovered", None)])
    observed = [(r["phase"], r.get("second")) for r in reports]
    if mode == "balloon" and observed[-1:] == [("balloon-device", None)]:
        observed.pop()  # Optional diagnostic emitted by newer runtimes, after recovery.
    if observed != expected:
        raise RuntimeError(f"Incomplete or out-of-order {mode} observations, expected {len(expected)} stages/samples")
    cold = reports[:cold_count]
    idle = reports[cold_count:cold_count + idle_seconds + 1]
    burst, recovered = reports[len(expected) - 2:len(expected)]
    if (burst.get("minimumTargetBytes") != min(s["requestedBytes"] for s in idle)
            or recovered.get("targetBytes") != FULL_BYTES
            or recovered.get("oom") != 0 or recovered.get("oomKill") != 0):
        raise RuntimeError("Unverified burst minimum, full VM recovery, or zero cgroup OOM counters")
    last = idle[-1]
    if mode == "balloon" and not (last.get("guestBalloonBytes", 0) > 0 and last["requestedBytes"] < FULL_BYTES):
        raise RuntimeError("Adaptive arm did not enter the burst with confirmed reclaimed guest pages")
    return cold, idle, recovered


def idle_metrics(samples):
    tail = samples[-10:]
    median = statistics.median(row["workerPhysicalBytes"] for row in tail)
    last = samples[-1]
    goal = 25 << 20
    pressure = [s["guestReclaimEvents"] for s in samples if "guestReclaimEvents" in s]
    return {"idleGuestPressureCounterChange": pressure[-1] - pressure[0] if pressure else None,
            "idleLastTenMedianBytes": median,
            "idleLastTenWorkerRangeBytes": [min(s["workerPhysicalBytes"] for s in tail), max(s["workerPhysicalBytes"] for s in tail)],
            "idleLastTenRequestedRangeBytes": [min(s["requestedBytes"] for s in tail), max(s["requestedBytes"] for s in tail)],
            "idleGoalBytes": goal, "idleLastTenMedianMeetsGoal": median <= goal,
            "idleMinimumBytes": min(s["workerPhysicalBytes"] for s in samples),
            "minimumRequestedBytes": min(s["requestedBytes"] for s in samples),
            "beforeBurstRequestedBytes": last["requestedBytes"],
            "finalGuestMemory": {key: last[key] for key in
                                 ("guestTotalBytes", "guestAvailableBytes", "guestBalloonBytes", "workloadUsageBytes") if key in last}}


def cycle_results(reports, durations):
    from retention import best_inflated_window, summarize_retention

    if [(r["phase"], r.get("second")) for r in reports[:12]] != [("cold", i) for i in range(12)]:
        raise RuntimeError("Missing same-worker cold baseline before repeated allocations")
    identity = (reports[0]["workerPID"], reports[0]["workerStartAbsoluteTime"])
    if min(identity) <= 0 or any((s["workerPID"], s["workerStartAbsoluteTime"]) != identity for s in reports[:12]):
        raise RuntimeError("Worker changed during the cold baseline")
    cold = statistics.median(r["workerPhysicalBytes"] for r in reports[2:12])
    cycles = []
    pos = 12
    previous_exit = None
    for number, duration in enumerate(durations, 1):
        start = pos
        while pos < len(reports) and reports[pos].get("cycle") == number:
            pos += 1
        group = reports[start:pos]
        result = {"cycle": number, "idleSeconds": duration, "valid": False}
        cycles.append(result)
        try:
            idle = [r for r in group if r["phase"] == "idle"]
            if [r["second"] for r in idle] != list(range(duration + 1)):
                raise RuntimeError("Missing or misordered cycle interval")
            if any((s["workerPID"], s["workerStartAbsoluteTime"]) != identity for s in idle):
                raise RuntimeError("Process identity differs from the cold worker")
            release = idle[0]["releaseUptimeNs"]
            if previous_exit is not None and release != previous_exit:
                raise RuntimeError("Idle interval does not start at the preceding recovery process exit")
            if any(s["releaseUptimeNs"] != release or not release <= s["sampleUptimeNs"] <= s["hostMonotonicNs"] for s in idle):
                raise RuntimeError("Inconsistent host monotonic timestamps since workload release")
            last = idle[-1]
            uninterrupted = next((i + 1 for i in range(len(idle) - 2, -1, -1)
                                  if (idle[i].get("guestBalloonBytes"), idle[i]["requestedBytes"]) !=
                                     (last["guestBalloonBytes"], last["requestedBytes"])), 0)
            result.update(idle_metrics(idle))
            result["bestInflatedWindow"] = best_inflated_window(
                [(s["secondsSinceRelease"], s["workerPhysicalBytes"], s.get("guestBalloonBytes"), s["requestedBytes"]) for s in idle],
                FULL_BYTES)
            result.update({"releaseUptimeNs": release,
                           "finalBalloonStableSeconds": (last["hostMonotonicNs"] - idle[uninterrupted]["hostMonotonicNs"]) / 1e9,
                           "firstFinalBalloonSeconds": idle[uninterrupted]["secondsSinceRelease"],
                           "maxHostSamplerLagSeconds": max(s["hostMonotonicNs"] - s["sampleUptimeNs"] for s in idle) / 1e9,
                           "retention": summarize_retention([(s["secondsSinceRelease"], s["workerPhysicalBytes"]) for s in idle], cold)})
            result["recovery"] = next((r for r in group if r["phase"] == "recovered"), None)
            _, _, recovered = validated_stages(group, "balloon", False, duration)
            if recovered.get("verifiedAllocationBytes") != 96 << 20 or recovered.get("guestBalloonBytes") != 0:
                raise RuntimeError("Missing verified 96 MiB allocation or actual balloon deflation after recovery")
            burst_start = group[-2]["burstStartUptimeNs"]
            if not last["hostMonotonicNs"] <= burst_start < recovered["releaseUptimeNs"]:
                raise RuntimeError("Final idle measurement did not precede the recovery burst")
            result["finalHostSamplerLagSeconds"] = (last["hostMonotonicNs"] - last["sampleUptimeNs"]) / 1e9
            result["finalHostSampleBeforeBurstSeconds"] = (burst_start - last["hostMonotonicNs"]) / 1e9
            result["valid"] = True
        except (KeyError, RuntimeError, ValueError) as error:
            result["error"] = str(error)
        previous_exit = group[-1].get("releaseUptimeNs") if group and group[-1]["phase"] == "recovered" else None
    extra = [r["phase"] for r in reports[pos:]]
    if extra not in ([], ["balloon-device"]):
        raise RuntimeError("Unexpected events after repeated recoveries")
    valid = all(c["valid"] for c in cycles)
    return {"valid": valid, "coldLastTenMedianBytes": cold, "cycles": cycles, "cycleIdleSeconds": durations,
            "idleLastTenMedianMeetsGoal": valid and all(c["idleLastTenMedianMeetsGoal"] for c in cycles)}


def measure(mode, executable, kernel, init_layer, workload_layer, output, private, compact, steady, idle_seconds,
            footprint_detail, prewarm, init_readahead_kib=None, cycle_durations=None):
    area = private / mode
    area.mkdir()
    baseline = virtual_machines()
    arguments = [str(executable), "benchmark", str(kernel), str(init_layer), str(workload_layer), str(area)]
    if mode == "balloon":
        arguments.append("--balloon")
        if compact:
            arguments.append("--compact")
        if steady:
            arguments.append("--steady-headroom")
    if idle_seconds != 100:
        arguments += ["--idle-seconds", str(idle_seconds)]
    if cycle_durations:
        arguments += ["--cycle-idle-seconds", ",".join(map(str, cycle_durations))]
    if prewarm:
        arguments.append("--prewarm")
    if init_readahead_kib is not None:
        arguments += ["--init-readahead-kib", str(init_readahead_kib)]
    proc = subprocess.Popen(arguments, stdin=subprocess.PIPE if cycle_durations else None, stdout=subprocess.PIPE, text=True)
    messages = queue.Queue()

    def receive():
        try:
            for line in proc.stdout:
                messages.put(line)
        finally:
            messages.put(None)

    threading.Thread(target=receive, daemon=True).start()
    worker = None
    reports = []
    deadline = time.monotonic() + (sum(cycle_durations) + 60 * len(cycle_durations) if cycle_durations else idle_seconds) + 140
    try:
        with (output / f"{mode}.jsonl").open("x") as log, (output / f"{mode}-driver.log").open("x") as driver_log:
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError(f"{mode} VM timed out")
                try:
                    line = messages.get(timeout=remaining)
                except queue.Empty:
                    raise TimeoutError(f"No response before {mode} deadline")
                if line is None:
                    break
                if not line.startswith("{"):
                    print(line, end="", file=driver_log, flush=True)
                    continue
                report = json.loads(line)
                if "phase" not in report:
                    continue
                phase = report["phase"]
                if phase in ("cold", "idle"):
                    if worker is None:
                        worker = attributed_worker(baseline, area / "init.ext4")
                    worker_pid, started = worker
                    resources = usage(worker_pid)
                    host_sample = time.clock_gettime_ns(time.CLOCK_UPTIME_RAW)
                    if resources.started != started:
                        raise RuntimeError("VZ worker identity changed during sampling")
                    report["workerPID"] = worker_pid
                    report["workerStartAbsoluteTime"] = started
                    report["workerAttribution"] = "private disk"
                    report["workerPhysicalBytes"] = resources.footprint
                    report["driverPhysicalBytes"] = usage(proc.pid).footprint
                    detail_at = (5,) if phase == "cold" else (15, idle_seconds - 7)
                    prefix = f"{mode}-{phase}"
                    if cycle_durations:
                        report["hostMonotonicNs"] = host_sample
                        if phase == "idle":
                            cycle = report["cycle"]
                            if cycle < 1 or cycle > len(cycle_durations):
                                raise ValueError("Unexpected elapsed-time cycle index")
                            report["secondsSinceRelease"] = (host_sample - report["releaseUptimeNs"]) / 1e9
                            prefix += f"-cycle-{cycle}"
                            length = cycle_durations[cycle - 1]
                            detail_at = {mark for mark in (15, 90, 150, 300, length - 7) if mark < length}
                    if footprint_detail and report["second"] in detail_at:
                        path = output / f"{prefix}-worker-second-{report['second']}"
                        capture_regions(worker_pid, path)
                        report["footprintDetail"] = path.with_suffix(".txt").name
                reports.append(report)
                print(json.dumps(report), file=log, flush=True)
                if cycle_durations and phase == "idle" and report["second"] == cycle_durations[report["cycle"] - 1]:
                    proc.stdin.write(f"sampled {report['cycle']}\n")
                    proc.stdin.flush()
            proc.wait(timeout=max(0, deadline - time.monotonic()))
    finally:
        stop_driver(proc)
        if proc.stdin is not None and cycle_durations:
            proc.stdin.close()
        try:
            boot_log = area / "boot.log"
            if boot_log.is_file():
                with boot_log.open("rb") as source, (output / f"{mode}-boot-tail.log").open("xb") as saved:
                    source.seek(max(0, os.fstat(source.fileno()).st_size - 128 * 1024))
                    saved.write(source.read(128 * 1024))
        finally:
            confirm_worker_exit(worker, baseline, area / "init.ext4")
    try:
        if worker is None:
            raise RuntimeError(f"{mode} probe produced no attributable worker samples (exit {proc.returncode})")
        read_ahead = verify_init_readahead(boot_log, init_readahead_kib)
        common = {"mode": mode, "workerPID": worker[0], "workerStartAbsoluteTime": worker[1], "workerExitConfirmed": True,
                  "workerAttribution": "private disk", "initDiskReadAhead": read_ahead,
                  "bootPressureMessages": boot_pressure_messages(boot_log),
                  "compactRequested": mode == "balloon" and compact, "steadyHeadroom": mode == "balloon" and steady}
        if cycle_durations:
            result = cycle_results(reports, cycle_durations)
            if proc.returncode:
                result.update({"valid": False, "idleLastTenMedianMeetsGoal": False, "error": f"Driver exited with status {proc.returncode}"})
            return {**common, **result}
        if proc.returncode:
            raise RuntimeError(f"{mode} benchmark exited with status {proc.returncode}")
        cold_samples, samples, recovered = validated_stages(reports, mode, prewarm, idle_seconds)
    except (RuntimeError, OSError, KeyError, ValueError) as error:
        failure = {"valid": False, "error": str(error), "exitStatus": proc.returncode, "trace": f"{mode}.jsonl",
                   "bootLogTail": f"{mode}-boot-tail.log" if boot_log.is_file() else None,
                   "bootPressureMessages": boot_pressure_messages(boot_log) if boot_log.is_file() else None,
                   "lastIdle": next((row for row in reversed(reports) if row["phase"] == "idle"), None),
                   "recovery": next((row for row in reversed(reports) if row["phase"] == "recovered"), None)}
        with (output / f"{mode}-invalid.json").open("x") as report:
            print(json.dumps(failure, indent=2), file=report)
        raise
    cold_median = statistics.median(s["workerPhysicalBytes"] for s in cold_samples[-10:]) if cold_samples else None
    return {**common, **idle_metrics(samples), "coldLastTenMedianBytes": cold_median,
            "idleSeconds": idle_seconds, "recovery": recovered}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("--init", type=Path, default=ROOT / ".build/guest/vminit-sync.tar")
    parser.add_argument("--kernel", type=Path, default=APPLE / "kernels/default.kernel-arm64")
    parser.add_argument("--output", type=Path)
    parser.add_argument("--mode", choices=("both", "stock", "balloon"), default="both")
    parser.add_argument("--compact", action="store_true", help="try guest compaction before initial inflation")
    parser.add_argument("--steady-headroom", action="store_true", help="retain additional idle headroom")
    parser.add_argument("--idle-seconds", type=int, default=100, help="idle observation period (100 to 1800)")
    parser.add_argument("--cycle-idle-seconds", help="comma-separated observation periods for successive recoveries in one VM")
    parser.add_argument("--footprint-detail", action="store_true",
                        help="record macOS worker categories at second 15 and seven seconds before the burst")
    parser.add_argument("--prewarm", action="store_true", help="record twelve cold samples on the same worker before warmup")
    parser.add_argument("--init-readahead-kib", choices=[16], type=int,
                        help="verify 16 KiB private guest init-disk read-ahead with a diagnostic image and prewarm")
    parser.add_argument("--require-idle-goal", action="store_true",
                        help="exit with status 1 after recording results if the balloon arm misses 25 MiB")
    args = parser.parse_args(argv)
    if args.require_idle_goal and args.mode == "stock":
        parser.error("--require-idle-goal requires the balloon arm")
    if args.mode == "stock" and (args.compact or args.steady_headroom):
        parser.error("adaptive policies need a balloon arm")
    if not 100 <= args.idle_seconds <= 1800:
        parser.error("--idle-seconds must be 100 to 1800")
    durations = None
    if args.cycle_idle_seconds is not None:
        try:
            durations = [int(v) for v in args.cycle_idle_seconds.split(",")]
        except ValueError:
            parser.error("--cycle-idle-seconds needs comma-separated integer durations")
        if (args.mode != "balloon" or not args.prewarm or args.idle_seconds != 100
                or not 2 <= len(durations) <= 12 or any(d < 100 or d > 1800 for d in durations)):
            parser.error("--cycle-idle-seconds requires --mode balloon --prewarm and 2–12 durations of 100–1800 s")
    if args.init_readahead_kib and (args.mode != "balloon" or not args.prewarm):
        parser.error("--init-readahead-kib requires --mode balloon --prewarm")
    base = ROOT / ".build/dockair-balloon"
    base.mkdir(parents=True, exist_ok=True)
    output = args.output or Path(tempfile.mkdtemp(prefix="evidence.", dir=base))
    output.mkdir(parents=True, exist_ok=True)
    print("Evidence:", output, flush=True)
    with private_disks(base) as private:
        init_layer, workload_layer = layers(args.init, private)
        results = []
        modes = ("stock", "balloon") if args.mode == "both" else (args.mode,)
        for mode in modes:
            print("Running", mode, flush=True)
            result = measure(mode, args.executable.resolve(), args.kernel, init_layer, workload_layer, output, private,
                             args.compact, args.steady_headroom, args.idle_seconds, args.footprint_detail, args.prewarm,
                             args.init_readahead_kib, durations)
            print(json.dumps(result), flush=True)
            results.append(result)
        evidence = {"kernel": str(args.kernel.resolve()), "kernelSHA256": file_digest(args.kernel),
                    "runtimeSHA256": file_digest(args.executable), "init": args.init.name,
                    "initArchiveSHA256": file_digest(args.init), "results": results}
        (output / "summary.json").write_text(json.dumps(evidence, indent=2) + "\n")
        if any(r.get("valid") is False for r in results):
            raise SystemExit("One or more repeated recovery cycles were unqualified. See summary.json and the raw trace.")
        if args.require_idle_goal and any(r["mode"] == "balloon" and not r["idleLastTenMedianMeetsGoal"] for r in results):
            raise SystemExit("The balloon arm missed the 25 MiB idle physical-footprint target.")


if __name__ == "__main__":
    main()

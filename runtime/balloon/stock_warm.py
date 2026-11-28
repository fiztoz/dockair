#!/usr/bin/env python3
"""Condition one stock Apple Container worker, hold it idle, and repeat the allocation."""
import argparse
import datetime
import hashlib
import json
from pathlib import Path
import plistlib
import re
import shutil
import statistics
import subprocess
import sys
import time
from urllib.parse import unquote, urlparse
import uuid

from benchmark import APPLE, attributed_worker, confirm_worker_exit, usage, virtual_machines
from stock_readahead import cached_arm64_manifest, checked_queues, command, read_json

MIB = 1 << 20
HOLD = 1800
EXPECTED = {
    "1": "986b0ded628eb429dd012bdaa098edf0fdf35c5d6cc201a4bee2d0bd38da7b73",
    "2": "99b897a52fbca2d1645d76e787281aff973dc933a9b99ae297b7918d095c56bf",
}


def save(path, value):
    staging = path.with_suffix(".tmp")
    staging.write_text(json.dumps(value, indent=2) + "\n")
    staging.replace(path)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def guest_state(cli, name):
    # Keep the mount and cgroup checks in the same exec process.
    probe = '''
        set -eu
        path=$(awk -F: '$1 == "0" {print $3}' /proc/self/cgroup)
        cg=/sys/fs/cgroup
        if [ -f "$cg$path/memory.max" ]; then cg="$cg$path"; fi
        grep -qx "$$" "$cg/cgroup.procs"
        cat /proc/sys/kernel/random/boot_id /proc/1/stat "$cg/memory.max" "$cg/memory.events"
    '''
    boot, stat, limit, *counters = command(cli, "exec", name, "/bin/sh", "-ec", probe).splitlines()
    events = {key: int(value) for key, value in (line.split() for line in counters)}
    if int(limit) != 256 * MIB or events["oom"] != 0 or events["oom_kill"] != 0:
        raise ValueError(f"Unexpected workload cgroup limit or OOM events: {limit}, {events}")
    return dict(bootID=boot, process1StartTicks=int(stat.rsplit(")", 1)[1].split()[19]),
                memoryLimit=int(limit), memoryEvents=events)


def run(cli, guest, workload, helper, out):
    out.mkdir(parents=True, exist_ok=False)
    name = "dockair-warm-" + uuid.uuid4().hex[:16]
    bundle = APPLE / "containers" / name
    disk = bundle / "initfs.ext4"
    before = virtual_machines()
    if bundle.exists():
        raise FileExistsError(bundle)
    init_digest = cached_arm64_manifest(cli, guest)
    workload_digest = cached_arm64_manifest(cli, workload)
    state = dict(name=name, initImage=guest, workload=workload, initManifest=init_digest,
                 workloadManifest=workload_digest, helperSHA256=sha(helper),
                 holdSeconds=HOLD, argv=sys.argv, utcStart=datetime.datetime.now(datetime.timezone.utc).isoformat())
    save(out/"state.json", state)
    identity = None
    samples = []

    def sample(log, phase, start, second=None):
        reading = usage(identity[0])
        if reading.started != identity[1]:
            raise RuntimeError("VZ worker identity changed")
        now = time.monotonic_ns()
        row = dict(phase=phase, second=second, monotonicNs=now, wallTimeNs=time.time_ns(), sincePhaseStartSeconds=(now-start)/1e9,
                   workerPID=identity[0], workerStartToken=identity[1], physicalBytes=reading.footprint)
        log.write(json.dumps(row, separators=(",", ":")) + "\n")
        samples.append(row)

    def dwell(log, phase, start, seconds):
        first = 0 if phase == "idle" else 1
        for second in range(first, seconds + 1):
            time.sleep(max(0, (start + second * 1_000_000_000 - time.monotonic_ns())/1e9))
            sample(log, phase, start, second)
            if phase == "idle" and second % 300 == 0:
                print(f"{second}/{seconds}s, VZ physical footprint {samples[-1]['physicalBytes']/MIB:.2f} MiB", flush=True)

    def burst(log, iv, phase):
        start = time.monotonic_ns()
        with subprocess.Popen([cli, "exec", name, "/tmp/.dockair-warm-allocate", iv],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as process:
            while process.poll() is None:
                if time.monotonic_ns() - start > 90_000_000_000:
                    process.kill()
                    raise TimeoutError(f"{phase} took over 90 s")
                sample(log, phase, start)
                time.sleep(0.1)
            exit_time = time.monotonic_ns()
            contents, error = process.communicate()
            if process.returncode:
                raise RuntimeError(f"{phase} allocation failed: {error}")
        proof = json.loads(contents)
        rss = re.fullmatch(r"RssAnon:\s+(\d+) kB", proof["residentAnonBeforeUnmap"])
        if (proof["sha256"] != EXPECTED[iv] or proof["bytes"] != 96*MIB or not proof["unmapped"]
                or not rss or int(rss[1])*1024 < 96*MIB):
            raise ValueError(f"{phase} failed independent workload verification: {proof}")
        return dict(**proof, execStartNs=start, execExitObservedNs=exit_time)

    try:
        command(cli, "create", "--name", name, "--label", "dockair.warm-study="+name,
                "--network", "none", "--cpus", "1", "--memory", "256M", "--init-image", guest, workload,
                "/bin/sh", "-c", 'echo "$1"; exec sleep 7200', "ready", name)
        command(cli, "start", name)
        if name not in (bundle/"stdio.log").read_text().splitlines():
            raise RuntimeError("Missing workload-ready marker")
        ready = time.monotonic_ns()
        identity = attributed_worker(before, disk)
        state.update(workerPID=identity[0], workerStartToken=identity[1], privateDisk=str(disk),
                     diskInode=disk.stat().st_ino)
        with (out/"samples.jsonl").open("x", buffering=1) as log:
            dwell(log, "cold", ready, 10)
            cfg = read_json(bundle/"runtime-configuration.json")
            workload_cfg = read_json(bundle/"config.json")
            program = Path(plistlib.loads((bundle/"service.plist").read_bytes())["ProgramArguments"][0])
            installed = Path(cli).resolve().parents[1]/"libexec/container/plugins/container-runtime-linux/bin/container-runtime-linux"
            kernel = Path(unquote(urlparse(cfg["kernel"]["path"]).path))
            if (program.resolve() != installed.resolve() or workload_cfg["runtimeHandler"] != "container-runtime-linux"
                    or kernel.resolve() != (APPLE/"kernels/default.kernel-arm64").resolve()
                    or sha(kernel) != sha(bundle/"kernel.bin")
                    or Path(cfg["initialFilesystem"]["source"]).parent.name != init_digest
                    or Path(cfg["containerRootFilesystem"]["source"]).parent.name != workload_digest):
                raise RuntimeError("Worker's runtime, kernel or filesystem deviated from selected inputs")
            command("/usr/bin/codesign", "--verify", "--strict", str(installed))
            state.update(kernel=str(kernel), kernelSHA256=sha(kernel), runtime=str(installed), runtimeSHA256=sha(installed),
                         queues=checked_queues(cli, name, (bundle/"vminitd.log").read_text(errors="replace"), "candidate"))
            # Stage the helper inside the disposable workload after its cold reading.
            with helper.open("rb") as binary:
                subprocess.run([cli, "exec", "-i", name, "/bin/sh", "-ec",
                                "cat > /tmp/.dockair-warm-allocate && chmod 500 /tmp/.dockair-warm-allocate"],
                               stdin=binary, check=True, timeout=30)
            staged = command(cli, "exec", name, "sha256sum", "/tmp/.dockair-warm-allocate").split()[0]
            if staged != state["helperSHA256"]:
                raise RuntimeError("Staged helper digest differs")
            state["beforeConditioning"] = guest_state(cli, name)
            state["conditioning"] = burst(log, "1", "conditioning")
            idle_start = state["conditioning"]["execExitObservedNs"]
            state.update(idleStartNs=idle_start, idleStartUTC=datetime.datetime.now(datetime.timezone.utc).isoformat())
            save(out/"state.json", state)
            print("Conditioning verified; starting 1800-second idle hold.", flush=True)
            dwell(log, "idle", idle_start, HOLD)
            if attributed_worker(before, disk) != identity or disk.stat().st_ino != state["diskInode"]:
                raise RuntimeError("Worker or private disk changed during idle")
            state["recovery"] = burst(log, "2", "recovery")
            after = state["afterRecovery"] = guest_state(cli, name)
            if any(after[k] != state["beforeConditioning"][k] for k in ("bootID", "process1StartTicks")):
                raise RuntimeError("Guest or initial workload process restarted")
            if attributed_worker(before, disk) != identity or disk.stat().st_ino != state["diskInode"]:
                raise RuntimeError("Recovery worker or disk changed")
            save(out/"state.json", state)
    finally:
        cfg = bundle/"runtime-configuration.json"
        if cfg.exists():
            owner = read_json(cfg)["containerConfiguration"]
            if owner["labels"].get("dockair.warm-study") != name or owner["id"] != name:
                raise RuntimeError("Refusing to clean an unexpected container")
            command(cli, "rm", "--force", name)
        confirm_worker_exit(identity, before, disk)
    if bundle.exists():
        raise RuntimeError("Owned workload still present")
    cold = [r["physicalBytes"] for r in samples if r["phase"] == "cold"]
    idle = [r["physicalBytes"] for r in samples if r["phase"] == "idle"]
    best, best_end = min((statistics.median(idle[end-9:end+1]), end) for end in range(9,len(idle)))
    latest = statistics.median(idle[-10:])
    summary = dict(**state, workerExitVerified=True, bundleRemoved=True, coldMedianBytes=statistics.median(cold),
                   warmLastTenMedianBytes=latest, gapTo25MiBBytes=latest-25*MIB,
                   bestTenMedianBytes=best, bestTenEndSecond=best_end, lowestSampleBytes=min(idle),
                   idleSampleCount=len(idle), endpointBytes=idle[-1],
                   minutes={str(m):statistics.median(idle[m*60-9:m*60+1]) for m in (1,5,10,15,20,25,30)})
    save(out/"summary.json", summary)
    print(f"Recovery verified; final ten samples {latest/MIB:.2f} MiB, {latest/MIB-25:.2f} MiB above target.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--init", required=True, help="loaded promoted guest reference")
    parser.add_argument("--helper", type=Path, required=True, help="static Linux arm64 build of workload/allocate_linux.go")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    cli = shutil.which("container")
    if not cli:
        parser.error("Apple Container must be installed and running")
    run(cli, args.init, "docker.io/library/alpine:3.22", args.helper, args.output)

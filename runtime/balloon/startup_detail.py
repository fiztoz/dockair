#!/usr/bin/env python3
"""Profile VM boot, workload start and guest-only cache eviction without a warm allocation."""
import argparse
import json
import shutil
import statistics
import subprocess
import time
from pathlib import Path

from benchmark import (FULL_BYTES, attributed_worker, confirm_worker_exit, file_digest, layers, private_disks,
                       stop_driver, usage, verify_init_readahead, virtual_machines)
from minimal.measure import Guest, category_snapshot


def before_exec_files(boot_log):
    prefix = "DOCKAIR_STARTUP_BEFORE_EXEC "
    with boot_log.open(errors="replace") as source:
        markers = [line[len(prefix):] for line in source if line.startswith(prefix)]
    if len(markers) != 1:
        raise ValueError("Expected a single pre-exec file-residency report from diagnostic PID 1")
    files = json.loads(markers[0])
    for path in ("/sbin/vminitd.stock", "/sbin/vmexec"):
        row = files[path]
        if (row["fileBytes"] <= 0 or row["totalPages"] <= 0 or row["residentBytes"] < 0
                or not 0 <= row["residentPages"] <= row["totalPages"]):
            raise ValueError(f"Incomplete pre-exec file-residency data for {path}")
    return files


def run(args, out, work):
    init, alpine = layers(args.init, work)
    disk = work / "init.ext4"
    before = virtual_machines()
    worker = None
    stages = {}
    cmd = [str(args.executable), "benchmark", str(args.kernel), str(init), str(alpine), str(work),
           "--balloon", "--startup-detail"]
    if args.init_readahead_kib:
        cmd += ["--init-readahead-kib", str(args.init_readahead_kib)]
    with (out / "driver.log").open("x") as transcript, (out / "driver-stderr.log").open("x") as stderr, \
            (out / "samples.jsonl").open("x") as samples:
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=stderr, text=True)
        guest = Guest(proc, transcript)
        deadline = time.monotonic() + 120
        try:
            for stage in ["created", "started", "cache-dropped"]:
                batch = []
                for second in range(10):
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        raise TimeoutError("Startup benchmark exceeded its deadline")
                    row = guest.expect(stage, timeout=min(40, remaining))
                    if row["second"] != second or row["requestedBytes"] != FULL_BYTES or row["guest"]["guestBalloonKiB"] != 0:
                        raise ValueError("Invalid startup stage sample or changed guest memory allowance")
                    if worker is None:
                        worker = attributed_worker(before, disk)
                    resources = usage(worker[0])
                    if resources.started != worker[1]:
                        raise RuntimeError("VZ worker identity changed")
                    row.update({"workerPID": worker[0], "workerStartAbsoluteTime": worker[1],
                                "workerPhysicalBytes": resources.footprint, "workerResidentBytes": resources.resident,
                                "workerWiredBytes": resources.wired})
                    batch.append(row)
                    print(json.dumps(row), file=samples, flush=True)
                    if second == 5:
                        snapshot = category_snapshot(worker[0], stage, out)
                values = [r["workerPhysicalBytes"] for r in batch]
                stages[stage] = {"medianWorkerBytes": statistics.median(values), "minWorkerBytes": min(values),
                                 "maxWorkerBytes": max(values), "guest": batch[-1]["guest"], "footprint": snapshot}
                print(stage, "median worker MiB", round(statistics.median(values)/1048576, 2),
                      "guest Cached MiB", round(batch[-1]["guest"]["meminfoKiB"]["Cached"]/1024, 2), flush=True)
            if proc.wait(timeout=max(0, min(15, deadline - time.monotonic()))) != 0:
                raise RuntimeError(f"Startup benchmark exited with status {proc.returncode}")
            if guest.messages.get(timeout=5) is not None:
                raise RuntimeError("Unexpected diagnostic reports after the last startup stage")
        finally:
            stop_driver(proc)
            try:
                guest.reader.join(timeout=5)
                if (work / "boot.log").is_file():
                    shutil.copyfile(work / "boot.log", out / "boot.log")
            finally:
                confirm_worker_exit(worker, before, disk)
    boot = out / "boot.log"
    verified = verify_init_readahead(boot, args.init_readahead_kib)
    return {"workerPID": worker[0], "workerStartAbsoluteTime": worker[1], "workerExitConfirmed": True,
            "workerAttribution": "private init disk", "stages": stages, "initReadaheadKiB": args.init_readahead_kib,
            "verifiedReadahead": verified["bootMarker"] if verified else None,
            "beforeStockExecFiles": before_exec_files(boot)}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("--kernel", type=Path, required=True)
    parser.add_argument("--init", type=Path, required=True, help="archive built with guest/build-image.py --startup-detail")
    parser.add_argument("--output", type=Path, required=True, help="new evidence directory")
    parser.add_argument("--init-readahead-kib", choices=[16], type=int)
    args = parser.parse_args()
    out = args.output.resolve()
    out.mkdir(parents=True)
    args.executable = args.executable.resolve(strict=True)
    args.kernel = args.kernel.resolve(strict=True)
    args.init = args.init.resolve(strict=True)
    with private_disks(out) as work:
        summary = run(args, out, work)
    for name, path in [("executable", args.executable), ("kernel", args.kernel), ("initArchive", args.init)]:
        summary[name + "SHA256"] = file_digest(path)
    (out / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")

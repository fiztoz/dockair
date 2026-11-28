# Minimal VZ memory control

The initramfs contains a single static Linux arm64 program, two mount points
and a console device. PID 1 verifies it is the only userspace process. The
launcher uses one vCPU, a virtio console, a traditional balloon, a read-only
private disk for worker identification and zero network interfaces. The guest
uses the initramfs as its root filesystem. The Apple Container service can stay stopped.

The [idle memory investigation](../../../docs/IDLE_MEMORY.md) covers the lean
kernel recipe, full workload measurements and recovery results.

From the repository root, build with Go, Xcode's Swift compiler and macOS
codesign, then run with the cached Apple kernel. Each output directory must be
new. The first run below reproduces the November 21 stock-kernel settings.

```sh
python3 runtime/balloon/minimal/build.py
artifacts=.build/dockair-balloon/minimal
python3 runtime/balloon/minimal/measure.py \
  --launcher "$artifacts/minimal-vz" --initramfs "$artifacts/initramfs.cpio.gz" \
  --boot-mib 384 --burst-mib 96 --targets 320,256,192,160,128,96,80,64,48 \
  --reserve-mib 16 --samples 12 --interval 1 --soak-samples 45 \
  --output .build/dockair-balloon/minimal-stock-repro
```

The harness identifies the macOS VZ worker from its open private disk and records
its PID and process start time. All stages in a run use that same live VM. Each
sample includes worker physical footprint, the driver's separate footprint, and
Linux memory counters. Stage summaries give the median of the last ten worker
samples. The Linux process fills and verifies the *entire* specified allocation
with pseudo-random data, holds it for measurement and unmaps it. After inflation
the host restores the boot allowance, waits for the actual balloon pages to reach
zero, then repeats the verified allocation. This is a diagnostic comparison with
a manually restored balloon. The full container benchmark exercises automatic
pressure recovery.

`--cold-only` stops after the cold samples. For a controlled device comparison,
repeat a cold run with the same launcher, initramfs and kernel, adding
`--workload-devices` and using a fresh output directory. This adds a virtio
entropy device, vsock, an empty virtiofs directory share and a second, sparse
512 MiB read/write block disk. Both disks stay unmounted and the share stays
empty. The control measures the cost of attaching these devices before workload I/O.

For a separate working-set attribution run, build with
`python3 runtime/balloon/minimal/build.py --track-working-set`. This writes
an instrumented archive under `.build/dockair-balloon/minimal-tracked/`.
Use it with the usual launcher and add `--track-working-set` to the measurement
command. Immediately before freeing its own mapping, PID 1 verifies that every
guest page is resident and has a distinct physical frame. It compares those
frames with Linux's `KPF_OFFLINE` state while held, after the last balloon
plateau, and after the full boot allowance has been restored. The report
contains only aggregate page counts. Linux 6.18 marks pages placed on the
balloon list offline. Compare the change in all offline pages with
`nr_balloon_pages` and confirm it returns to baseline on deflation when
interpreting the count. The host samples still measure the whole VZ worker.

## Repeated allocation and recovery

To measure retention on one worker, use the lean 16 KiB kernel from the
[kernel recipe](../../../docs/IDLE_MEMORY.md#reproducing-the-kernel-comparison).
Set `kernel` to the absolute path of its `out/16k/Image` and run:

```sh
artifacts=.build/dockair-balloon/minimal
python3 runtime/balloon/minimal/measure.py \
  --launcher "$artifacts/minimal-vz" --initramfs "$artifacts/initramfs.cpio.gz" \
  --kernel "$kernel" --boot-mib 384 --burst-mib 96 --targets 64 \
  --reserve-mib 16 --samples 12 --interval 1 --cycles 3 --cycle-seconds 180 \
  --output .build/dockair-balloon/minimal-cycles-repro
```

Each cycle begins with a verified 96 MiB allocation. The guest unmaps it,
then the host samples until Linux has enough available memory for 320 MiB
of inflation and a 16 MiB reserve. The 180-second clock starts when Linux
reports 320 MiB in the balloon. Every idle sample checks that count and the
guest's OOM and direct reclaim counters. At the end of the interval the
host commands a restore to the boot allowance and waits for Linux to
report zero balloon pages before the next verified allocation. Three cycles
exercise four allocations, including the recovery after the final interval.

`samples.jsonl` records monotonic timestamps and worker physical footprint.
`cycles.json` preserves each completed cycle, including the observed release,
confirmed inflation and restored allocation. Each cycle has macOS footprint
category snapshots near the start, midpoint and end of the fixed-balloon
interval. `summary.json` also records the boot artifact hashes and confirmed
worker exit. The time from release includes any wait for Linux to update its
available-memory counters. The time at fixed inflation begins after that wait.
An unreached footprint threshold gives a lower bound through the final
pre-restore measurement. The aggregate trace cannot identify how long any
particular guest page remained charged.

### Measure inflation before the first workload allocation

Add `--inflate-before-first-burst` in cycle mode to measure two matched
fixed-inflation holds on one private worker. The first precedes the first
96 MiB mapping. The host then restores the full allowance, verifies and
releases the mapping, repeats the hold and verifies a second allocation
after restore. Both windows check actual Linux balloon pages, available
memory, direct reclaim and OOM kills. The host checks the worker identity,
records physical footprint at one-second intervals, and takes category
snapshots near the start, middle and end of each hold. The host commands
both restores in this one-process diagnostic. [25 MiB feasibility](../../../docs/IDLE_MEMORY_FEASIBILITY.md)

```sh
python3 runtime/balloon/minimal/measure.py \
  --launcher "$artifacts/minimal-vz" --initramfs "$artifacts/initramfs.cpio.gz" \
  --kernel "$kernel" --boot-mib 384 --burst-mib 96 --targets 64 \
  --reserve-mib 16 --samples 12 --interval 1 --cycles 1 --cycle-seconds 60 \
  --inflate-before-first-burst --output .build/dockair-balloon/minimal-preallocation-repro
```

Select the lean 16 KiB-page kernel for comparison to the full-workload
experiments. A target of 64 MiB requests 320 MiB of inflation on this
384 MiB VM. `summary.json` includes the untouched cold baseline, the
`preallocation` result and `cycles[0]` for the post-allocation result.

## Stock-kernel control on November 21, 2026

Kernel `vmlinux-6.18.56-208-debug`, SHA-256
`98a1005f8cc395e99b85775b9dce2b239190520b102bf549f4225104dcd7f511`.
The 384 MiB VM measured **92.78 MiB cold**, **185.06 MiB** with the 96 MiB
allocation held and **185.45 MiB** after unmapping it. Linux subsequently
confirmed **304 MiB** in balloon pages while the worker stayed at **185.44
MiB** for the final 45-sample soak. Linux recorded zero direct reclaim and OOM
kills. A second verified 96 MiB allocation completed after restoration and the
worker exited. The stock kernel and minimal userspace alone exceeded the
25 MiB goal even before warmup.

## Testing the kernel-sized host allocation

The stock cold snapshot recorded **29.15625 MiB** of dirty `Malloc Large`
memory in the VZ worker. To test whether the kernel input contributed to that
allocation, a second cold boot used the identical launcher, initramfs and
384 MiB VM configuration. Its private kernel copy added 8 MiB of trailing
zero bytes and increased the ARM64 boot header's `image_size` field by 8 MiB.
The unmodified header with just the 8 MiB trailer was rejected before boot.
This command creates the accepted diagnostic copy.

```sh
python3 - <<'PY'
from pathlib import Path
import struct

stock = Path.home() / "Library/Application Support/com.apple.container/kernels/default.kernel-arm64"
image = bytearray(stock.read_bytes())
assert image[56:60] == b"ARMd"
extra = 8 << 20
image.extend(bytes(extra))
span, = struct.unpack_from("<Q", image, 16)
struct.pack_into("<Q", image, 16, span + extra)
with Path(".build/dockair-balloon/minimal/kernel-padded-repro").open("xb") as target:
    target.write(image)
PY
python3 runtime/balloon/minimal/measure.py \
  --launcher "$artifacts/minimal-vz" --initramfs "$artifacts/initramfs.cpio.gz" \
  --kernel "$artifacts/kernel-padded-repro" --boot-mib 384 \
  --cold-only --samples 12 --interval 1 \
  --output .build/dockair-balloon/minimal-padding-repro
```

The region grew by **exactly 8 MiB** to **37.15625 MiB**. Linux reported
359,284 KiB `MemTotal` in both guests. Total worker footprint rose by
11.125 MiB to 103.91 MiB, including a separate 3.11 MiB change in
`App-Specific Tag 1`. The controlled result identifies a host allocation
that scales with the kernel image. The total footprint also varied between the
two workers. Local evidence is in `.build/dockair-balloon/minimal-stock-384/`
and `.build/dockair-balloon/minimal-padded-declared-384/`.

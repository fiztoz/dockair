# Phase 2 idle VM memory

Four fresh workers alternated Apple's published `vmexec` and the opt-in
slim helper. After 30 idle minutes the two pairs measured **90.92 versus
89.50 MiB** and **107.59 versus 99.47 MiB**, published then slim. All
four automatically recovered another **96 MiB**. The earlier
**100.22 versus 222.24 MiB** gap did not recur. The closest fresh endpoint
remains **64.50 MiB above the 25 MiB target**. The slim helper reduced
host footprint at startup by **3.98 MiB** in a separate matched test.
[Alternating workers](#alternating-published-and-slim-vmexec-on-fresh-workers) · [Slim helper build and startup](#slim-vmexec-in-the-opt-in-guest) · [Feasibility and operating targets](IDLE_MEMORY_FEASIBILITY.md)

## What was measured

The experiments used **25 MiB of macOS physical footprint per idle VZ
worker** as a research target and checked a subsequent 96 MiB workload
allocation. Phase 2 now uses the recorded results as a baseline and
prioritizes developer workflows. [Current Phase 2 priorities](PHASE2.md#current-phase-2-priorities)

The host was an
Apple Silicon Mac running macOS 27.2.1 (26B131) with 16 KiB host pages.
Each run used a private VM and disk. Cold, warm, balloon and recovery samples
within a run track one worker. Changing the boot kernel requires a new VM and
worker. The stock Apple Container configuration and the DockAir stock runtime
selection stay independent of these experiments.

The host sampler reads `proc_pid_rusage` and records categories from macOS
`footprint`. Its dirty category charges include swapped or compressed pages.
Driver memory is recorded separately. Linux `MemAvailable`, workload cgroup
usage and `nr_balloon_pages` help explain the host measurement. Each quantity
has different accounting rules.

## Stock kernel controls

The previously reported **266.1 MiB** was the median of ten samples spanning
two balloon targets. Repeating that exact workload, guest image, executable and
kernel yielded **197.0 MiB** and successful automatic recovery. Both runs had
zero cgroup OOM events. This variation makes one end-of-run median a poor
estimate of a fixed minimum.

Two policy controls used the full Apple init and Alpine workload at the same
256 MiB workload limit and 384 MiB VM boot allowance. Guest compaction before
inflation measured **315.9 MiB**. Keeping additional idle headroom avoided the
direct-reclaim reset and held a **229.4 MiB** plateau with 191 MiB of balloon
pages. Both restored the original allowance under load. The stock VZ device's
negotiated feature string included traditional inflate/deflate and deflate on
OOM. Free-page hinting and free-page reporting were absent. Enabling reporting
in the Linux build alone cannot supply the missing host protocol.

The one-process diagnostic guest used the same stock kernel, one vCPU, 384 MiB
boot allowance and a private VZ worker. PID 1 filled a 96 MiB anonymous mapping
with varying bytes, verified its contents and unmapped it.

| Stage on the same stock-kernel worker | Worker footprint | Observation |
|---|---:|---|
| Cold | 92.78 MiB | 56.20 MiB in App-Specific Tag 1 and 29.16 MiB in Malloc Large |
| 96 MiB held | 185.06 MiB | The guest process occupied about 101 MiB RSS |
| After unmap | 185.45 MiB | Guest RSS fell to 5.39 MiB; the tagged host charge remained about 149 MiB |
| 304 MiB confirmed in the balloon | 185.44 MiB | Stable across the final ten samples of a 45-second soak, with about 18 MiB still available in Linux |

After a commanded restore, PID 1 verified a second 96 MiB allocation and
reported zero OOM kills. In the DockAir workload benchmark the runtime must
detect activity and restore the boot allowance automatically.

A separate cold-boot control added 8 MiB of zero padding to a private copy of
the stock Image and adjusted the ARM64 `image_size` header for the larger span.
Linux reported the same `MemTotal`. The single large allocation increased
from **29.15625 to 37.15625 MiB**. The tagged region also varied between boots.
The exact 8 MiB response identifies an image-size-dependent host allocation.
The same-worker hold/release test independently shows host backing can remain
charged after the guest has freed the workload pages.
[Bare guest, protocol and padding control](../runtime/balloon/minimal/README.md)

## Reproducing the kernel comparison

The two diagnostic kernels use upstream Linux 6.18.56, the same arm64 config
fragment, build container and compiler. The fragment selects 4 KiB or 16 KiB
guest pages. Linux derives additional differences in translation tables and
allocation orders from that selection. Both keep the virtio block, console,
vsock and balloon drivers built in. The build writes each resolved config,
image checksum and Alpine package inventory into the chosen output directory.
These are experimental boot images for this benchmark.

From the checkout, with the Apple service running and Alpine 3.22 cached:

```sh
study="$(mktemp -d "$PWD/.build/dockair-balloon/kernel-study.XXXXXXXX")"
mkdir "$study/source" "$study/out"
curl -fL https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.18.56.tar.xz \
  -o "$study/source/linux-6.18.56.tar.xz"
container run --rm --cpus 6 --memory 3g --env BUILD_JOBS=6 \
  -v "$study/source:/source:ro" -v "$PWD/runtime/balloon/minimal:/recipe:ro" \
  -v "$study/out:/output" alpine:3.22 sh /recipe/build-kernel.sh
```

The recipe verifies the downloaded archive against its pinned SHA-256 before
compiling. Select each Image with the benchmark's `--kernel` option. The
standalone benchmarks can run with the Apple service stopped.

### Same-worker minimal guest results

The launcher, one-process initramfs, 384 MiB boot allowance, 96 MiB verified
allocation, 1 s sample interval and 45-s soak were identical for all three
kernel runs. Each median uses the last ten samples of the indicated stage.

| Linux 6.18.56 kernel | Cold | After guest unmap | Warm idle after balloon soak | Actual Linux balloon | Kernel-sized host allocation |
|---|---:|---:|---:|---:|---:|
| Installed Kata, 4 KiB pages | 92.78 MiB | 185.45 MiB | 185.44 MiB | 304 MiB | 29.16 MiB |
| Diagnostic, 4 KiB pages | 36.55 MiB | 133.23 MiB | 127.78 MiB | 320 MiB | 6.14 MiB |
| Diagnostic, 16 KiB pages | 37.73 MiB | 134.50 MiB | 102.95 MiB | 320 MiB | 6.55 MiB |
| Diagnostic, 16 KiB pages, independent repeat | 37.75 MiB | 134.53 MiB | 84.23 MiB | 320 MiB | 6.55 MiB |

All four verified the second 96 MiB allocation after restore and recorded zero
guest OOM kills. Linux booted with the requested page size in each case. In the
16 KiB run, the tagged host charge fell from about 120 MiB after unmap to
88.95 MiB at the final plateau. Kernel page size also changes page tables and
allocator behavior. These runs cannot establish how much of the difference
comes from alignment alone. The two lean 16 KiB runs used identical launcher,
kernel and guest bytes. The last-ten medians of their 45-second soaks
differed by 18.72 MiB.
The lower result was **59.23 MiB above the target**, with zero direct reclaim
and 30.75 MiB available inside Linux immediately before the commanded restore.

A separate capacity test gave the same lean 16 KiB kernel, launcher and
one-process image a **160 MiB** boot allowance. It measured **39.84 MiB
cold** and **131.86 MiB warm** after inflating by 112 MiB. Linux had 18.55
MiB available, reported zero direct reclaim or OOM kills and verified the
second 96 MiB allocation after restoration. This smaller VM did not improve
the observed minimum. To reproduce, use the minimal guest command with the
lean 16 KiB kernel, `--boot-mib 160` and `--targets 128,96,80,64,48`.

The lean 4 KiB minimal guest also booted twice with an identical launcher to
measure device overhead. Adding the full workload's entropy device, vsock,
empty virtiofs share and second block disk raised the cold footprint from
**36.55 to 38.13 MiB**. The full guest on that kernel measured **165.15 MiB**
before warmup. Unused device attachment accounts for 1.58 MiB of this
difference. The full guest also reads its init and execution helpers from disk.

### Which freed workload pages reached the balloon

An instrumented 16 KiB minimal guest tracked the physical frames of its own
96 MiB allocation immediately before unmapping it. Only aggregate counts
left the guest. Of 6,144 distinct workload frames, 3,340 were marked offline
at the final soak: **52.19 MiB, or 54.36% of the freed working set**.
Linux marked 20,480 frames offline in total, exactly matching its 320 MiB
balloon count. Both counts started at zero and returned to zero after restore.

On this same worker the post-unmap footprint was **134.78 MiB**, and after
inflation and a 45-second soak it was **134.77 MiB**. The tagged host category
remained 120.77 MiB. PID 1 verified a second 96 MiB allocation and recorded
zero direct reclaim or OOM kills. Some workload pages missed the balloon,
but the guest handing others back produced no measurable net reduction on
this run. macOS exposes aggregate charges here. The experiment cannot map
each returned guest frame to a specific host charge.


## Full DockAir workload

Each run started the same Alpine `sleep` workload with Apple's guest agent and
the DockAir receiver. On one worker per run, the probe recorded cold samples,
ran a 96 MiB allocation, waited 150 seconds for adaptive ballooning, then
required a second 96 MiB allocation to complete. All three runs below used
the same runtime executable, init image, 384 MiB VM allowance, 256 MiB
workload limit and experimental `--steady-headroom` policy. The stock-kernel
row uses the opt-in balloon runtime with the installed Kata kernel.

| Kernel | Cold | After first allocation, before inflation | Warm idle | Actual balloon before recovery |
|---|---:|---:|---:|---:|
| Installed Kata, 4 KiB | 217.28 MiB | 315.4 MiB | 257.14 MiB | 193 MiB |
| Diagnostic, 4 KiB | 165.15 MiB | 263.3 MiB | 264.78 MiB | 221 MiB |
| Diagnostic, 16 KiB | 169.20 MiB | 268.8 MiB | 185.27 MiB | 216 MiB |

All three restored the original VM allowance automatically and recorded zero
workload cgroup OOM events or kills. On the lean 4 KiB kernel the guest also
logged a failed order-1 atomic allocation in the `vminitd` cgroup during
recovery. On the lean 16 KiB kernel Linux recorded direct reclaim during the
run. The builds are measurement kernels with limited workload coverage.

Using the ordinary opt-in controller with the lean 16 KiB kernel produced a
lower 163.64 MiB final median, but Linux had already returned to **zero**
balloon pages and the VM had its full 384 MiB allowance before the burst.
Two pressure-triggered restores occurred during idle. The probe correctly
rejected this run as evidence of recovery from a shrunken VM.

### Where startup memory goes

A separate pair of cold boots used the same signed probe, diagnostic guest
image and lean 4 KiB kernel. PID 1 recorded file residency with `mincore` and
the host sampled the worker ten times at each stage. Both Apple binaries
started with zero resident pages. The treatment changed only the read-ahead
on the guest's init disk, from the observed 8192 KiB to 16 KiB, and verified
the setting before the guest agent executed.

| Stage | Worker, original read-ahead | Worker, 16 KiB read-ahead | Linux file cache, original / 16 KiB |
|---|---:|---:|---:|
| VM and guest agent created | 102.05 MiB | 63.16 MiB | 63.37 / 24.66 MiB |
| Container workload started | 166.68 MiB | 82.37 MiB | 125.53 / 41.46 MiB |
| After guest-only `sync` and `drop_caches=3` | 167.22 MiB | 83.13 MiB | 27.16 / 25.81 MiB |

At workload start, `vminitd.stock` and `vmexec` accounted for **121.10 MiB**
of the original cache. With reduced read-ahead their resident pages occupied
**37.03 MiB**. Preventing these reads reduced cold worker footprint by
**84.31 MiB**. Evicting pages after startup released 98.37 MiB of guest
cache in the control, while its worker footprint stayed above 167 MiB. This
explains how a guest can have free memory while the host still charges for
pages the guest touched at startup.

### Read-ahead and recovery under load

The full 16 KiB comparison kept the diagnostic guest image, signed runtime,
kernel and Alpine image identical between boots. Each arm used its own
worker, performed the same warmup, sampled at
the same times and started the recovery burst at the fixed 150-second mark.
The host verified the guest's read-ahead setting from its boot log.

| Init-disk read-ahead and controller | Cold | Last-ten warm median | Balloon immediately before burst | Recovery from inflation |
|---|---:|---:|---:|---|
| Original 8192 KiB, steady headroom | 169.45 MiB | 285.16 MiB | 0 MiB | Rejected. Direct reclaim restored the entire allowance before the burst |
| Original 8192 KiB, steady headroom, independent repeat | 169.36 MiB | 283.60 MiB | 214 MiB | Passed. Idle pressure counter increased by 127 |
| 16 KiB, steady headroom | 84.99 MiB | 184.80 MiB | 216 MiB | Passed. Zero idle pressure-counter increases and zero workload OOMs or kills |
| 16 KiB, steady headroom, independent repeat | 85.06 MiB | 184.88 MiB | 215 MiB | Passed with the same recovery and pressure results |
| 16 KiB, ordinary opt-in controller | 84.82 MiB | 168.00 MiB | 279 MiB | Passed. Zero idle pressure-counter increases, guest allocation warnings or workload OOMs |
| 16 KiB, ordinary opt-in controller, independent repeat | 84.90 MiB | 184.72 MiB | 279 MiB | Passed with the same recovery and pressure results |

Cold read-ahead savings can be measured independently of balloon behavior.
The original-read-ahead control experienced direct reclaim at second 136.
Its 96 MiB workload completed, but it entered the burst with no balloon
pages. Its warm footprint documents that run and its pressure reset.
The qualified original-read-ahead repeat ranged from 224.69 to 285.08 MiB
across its final ten samples even with a constant guest target. Both
reduced-read-ahead steady-headroom runs held their final footprints across all ten
samples. Their medians were about 99 MiB below the qualified control on
this host.

In the first reduced-read-ahead worker, the tagged host allocation was
70.62 MiB cold, 170.25 MiB after warmup and 170.42 MiB near the end of idle.
Its kernel-sized allocation was 6.55 MiB. The repeat had 170.45 MiB in the
same tagged category near the end of idle. Nearly all the increase after the
workload's first allocation appeared in that category, and the charge persisted
with 216 MiB of confirmed balloon pages in the first run.

With the ordinary controller's 64 MiB headroom, Linux inflated the balloon
further. The first run still charged 153.61 MiB to the tagged host category
near the burst. macOS included 94.19 MiB of swapped or compressed pages
within that charge. The 168.00 MiB worker footprint measures the host's
accounting cost and should not be read as 168 MiB of uncompressed RAM.
The repeat reached exactly the same 105 MiB guest target and 279 MiB of
balloon pages, yet held a 184.72 MiB worker footprint. **168.00 MiB was
the best final median in these 150-second full-workload runs**.

### Reproducing the full workload and startup tests

Build the signed runtime with `runtime/balloon/build.sh` and set `probe` to the
absolute path of the executable inside its output bundle. Set `study` to the
kernel build directory above. From the checkout:

```sh
python3 guest/build-image.py --output .build/guest/memory-control.tar
python3 runtime/balloon/benchmark.py "$probe" \
  --init .build/guest/memory-control.tar --kernel "$study/out/16k/Image" \
  --mode balloon --prewarm --idle-seconds 150 --footprint-detail --steady-headroom \
  --output .build/dockair-balloon/full-control-repro

python3 guest/build-image.py --startup-detail --output .build/guest/memory-diagnostic.tar
python3 runtime/balloon/startup_detail.py "$probe" \
  --init .build/guest/memory-diagnostic.tar --kernel "$study/out/4k/Image" \
  --output .build/dockair-balloon/startup-control-repro
python3 runtime/balloon/startup_detail.py "$probe" \
  --init .build/guest/memory-diagnostic.tar --kernel "$study/out/4k/Image" \
  --init-readahead-kib 16 --output .build/dockair-balloon/startup-treatment-repro
```

Use fresh output directories. The cold startup probe uses a dedicated image
with a read-only memory sampler. The cache drop runs inside this disposable
Linux VM. Nothing is installed in the Apple API server or its image store.
The [minimal guest instructions](../runtime/balloon/minimal/README.md) cover
the one-process guest and its independently verified recovery allocation.

For the warm read-ahead comparison, run `benchmark.py` with that same
diagnostic archive, the lean 16 KiB kernel and a fresh directory for each
run. Run each command independently so a rejected control is preserved
and the two treatment measurements can still be collected.

```sh
measure_arm() {
  arm="$1"
  shift
  python3 runtime/balloon/benchmark.py "$probe" \
    --init .build/guest/memory-diagnostic.tar --kernel "$study/out/16k/Image" \
    --mode balloon --prewarm --idle-seconds 150 --footprint-detail \
    --steady-headroom --output ".build/dockair-balloon/full-repro-$arm" "$@"
}
measure_arm control
measure_arm reduced --init-readahead-kib 16
measure_arm reduced-repeat --init-readahead-kib 16
```

For the ordinary opt-in controller runs, omit `--steady-headroom`, retain
`--init-readahead-kib 16` and use fresh output directories for both trials.

`--require-idle-goal` additionally makes a warm median above 25 MiB fail
after the evidence has been saved.

## Repeated 96 MiB allocations on one live worker

The earlier 150-second tests used a new worker for each independent repeat.
This experiment keeps one VM running for all three cycles in each of two
runs. Each starts with a cold baseline, uses the lean 16 KiB kernel and a
384 MiB boot allowance, and uses a private disk to identify the VZ worker.
Process start time is checked throughout. The next allocation begins only
after the current idle window ends.

- The one-process guest fills and verifies a 96 MiB mapping, unmaps it,
  and reports Linux's balloon counters. Each 180-second hold starts when
  the guest confirms 320 MiB of balloon pages. The probe then commands a
  restore, waits for zero balloon pages, and verifies another 96 MiB
  allocation. That allocation supplies the next cycle's working set.
- The full DockAir guest uses the ordinary opt-in controller, 16 KiB
  init-disk read-ahead and the same 256 MiB cgroup limit as the earlier
  test. Its planned idle windows are 300, 300 and 600 seconds, measured
  from observed exit of the allocation process. Each window ends with a
  96 MiB allocation that must succeed after entering with confirmed
  inflation. The controller must restore the 384 MiB allowance.

The measured quantity is the entire worker's macOS physical footprint.
A fall of 16 MiB from the cycle's first-ten median measures a material
partial release. A return to within 8 MiB of the same worker's cold median
measures a return near baseline. A sustained crossing requires ten consecutive
observations spanning at least nine seconds, with no gap longer than 2.5
seconds. The 25 MiB project target and final-ten medians are reported
separately. If the footprint stays above a threshold until the next burst,
the elapsed time is a lower bound on retention. Host counters cannot identify
individual pages from one burst after the guest reuses them in another.

The minimal worker started cold at **37.75 MiB**. Each confirmed 320 MiB
inflation lasted just over 180 seconds. All three subsequent 96 MiB
allocations passed after restore. Linux recorded zero OOM kills and zero
direct reclaim. The worker exited after the final verification.

| Minimal guest cycle | Worker at unmap | Seconds from unmap to end of hold | Warm last-ten median | Tagged host charge at end |
|---|---:|---:|---:|---:|
| 1 | 133.83 MiB | 198.36 | 131.75 MiB | 117.75 MiB |
| 2 | 205.59 MiB | 201.41 | 159.41 MiB | 145.34 MiB |
| 3 | 233.27 MiB | 199.47 | 151.84 MiB | 137.72 MiB |

The first sustained drop of at least 16 MiB began **21.35 s** after release
in cycle 2 and **19.43 s** after release in cycle 3. It was confirmed at
30.40 s and 28.47 s, respectively. Cycle 1 never showed a drop that large.
The minimal worker's lowest warm median with confirmed inflation,
**131.75 MiB**, remained **106.75 MiB above the
target**. It also stayed above its cold median plus 8 MiB throughout the
sampled windows. Local evidence is in
`.build/dockair-balloon/minimal-lean-16k-cycles-3x180-reserve/`.

The full workload's cold worker median was **85.04 MiB**. The table gives
host medians from the first and last ten seconds sampled after release.
A fixed endpoint can occur while the controller is still changing its
requested target. The last column records Linux's actual balloon size
immediately before each recovery.

| Full DockAir cycle | Post-release median | Idle window | Warm last-ten median | Actual balloon at next burst |
|---|---:|---:|---:|---:|
| 1 | 185.49 MiB | 300 s | 184.75 MiB | 160 MiB |
| 2 | 276.42 MiB | 300 s | 265.05 MiB | 160 MiB |
| 3 | 306.28 MiB | 600 s | **101.84 MiB** | 278 MiB |

The first two cycles showed no sustained 16 MiB drop within five minutes.
In cycle 3, the first sustained drop began **129.05 seconds** after release
and was confirmed at 138.05 seconds. The **101.56 MiB** rolling median
covered seconds 287.05–296.06. With 277 MiB of actual balloon pages and a
constant target, the worker stayed between 101.56 and 101.72 MiB for
**213 seconds**. At the final sample (600.06 seconds) its footprint was
still above both 25 MiB and the near-cold threshold of 93.04 MiB.
The run bounds how long the charge persisted. It ends at the recovery
burst, so it cannot establish when a later return to cold would occur.

Within cycle 3, macOS reported 291.61 MiB in `App-Specific Tag 1` at
second 15, 198.56 MiB at second 150, 86.88 MiB at second 300 and
87.16 MiB at second 593. This category accounted for nearly all of
the worker's net decline. Its last sample included 59.66 MiB in the
swapped/compressed subset. All 125 passive host-pressure samples (15 seconds
apart) reported the same system pressure level, and the host's swapout
counter was unchanged during that observation. These system-wide counters
do not identify the cause of the tagged charge reduction.

All three bursts verified the 96 MiB workload, restored the full 384 MiB
allowance automatically and recorded zero actual balloon pages after restore.
Cycle 1's Linux reclaim counter rose by 486. The counter did not increase
during cycles 2 or 3. All three had zero workload cgroup OOM events or
kills, and the guest log contained no kernel allocation failures. The VZ
worker exited and the probe removed its private disks. Native evidence is
in `.build/dockair-balloon/workload-repeated-16k-300-300-600/`.

Run the full test using the same opt-in executable, diagnostic archive and
lean kernel built above. The ordinary controller is selected by the absence
of the experimental headroom flag.

```sh
python3 runtime/balloon/benchmark.py "$probe" \
  --init .build/guest/memory-diagnostic.tar --kernel "$study/out/16k/Image" \
  --mode balloon --prewarm --init-readahead-kib 16 --footprint-detail \
  --cycle-idle-seconds 300,300,600 --output .build/dockair-balloon/full-cycles-repro
```

## Thirty-minute hold on one full-workload worker

The ten-minute worker had exited after its final recovery. A fresh private
worker repeated the two five-minute conditioning cycles, using the same signed
runtime executable, lean 16 KiB kernel, diagnostic guest archive, init-disk
read-ahead and ordinary balloon policy. The Alpine `sleep` workload stayed
alive on this worker from cold sampling through the final recovery. The
30-minute clock started when the preceding 96 MiB allocation process exited.
The cold reference for this run was **84.86 MiB**. The prior worker measured
**85.04 MiB**.

The conditioning cycles ended at **130.95** and **96.22 MiB**. Their
recovery bursts began with 278 and 274 MiB in the balloon. Each verified
the next 96 MiB allocation and automatically restored the 384 MiB allowance.
The third cycle began at a first-ten median of **165.06 MiB**. Its first
sustained drop of at least 16 MiB began at 110.02 seconds and was confirmed
at 120.05 seconds.

| Minutes since release | Host worker, trailing ten-sample median | Actual guest balloon at checkpoint |
|---:|---:|---:|
| 5 | 131.61 MiB | 0 MiB |
| 10 | 99.84 MiB | 279 MiB |
| 15 | 99.63 MiB | 0 MiB |
| 20 | 99.88 MiB | 278 MiB |
| 25 | 99.80 MiB | 0 MiB |
| 30 | **100.22 MiB** | **277 MiB** |

Across 1,801 observations over **1,800.02 seconds**, the lowest single
sample was **99.56 MiB**. The lowest ten-sample median at constant
confirmed inflation was **99.63 MiB** at seconds 596.04–605.05. Every sample
from minute 10 through minute 30 fell between **99.63 and 100.22 MiB**.
The endpoint was **15.36 MiB above cold** and **75.22 MiB above target**.
Even the lowest individual sample was above the near-cold threshold of
92.86 MiB. This bounds the duration of the excess host charge on this run.

The third hold included seven observed returns to zero balloon pages.
Inflation held at 277 MiB for the final 166 seconds. The host recorded its
last sample before the next burst. The guest then verified all **96 MiB**,
the controller restored the **384 MiB** allowance, and actual balloon
pages returned to zero. All three bursts had zero workload cgroup OOM
events or kills. The guest kernel logged zero page-allocation failures.
The combined Linux direct-scan, swap and OOM counter increased by 824 in
the first idle window and stayed flat in the second and third. It increased
by 64,778 and 832,243 over the gaps containing the first two recoveries.

At second 15 the worker had **150.23 MiB** in macOS's `App-Specific Tag 1`.
That charge was **84.83 MiB** at minute 10 and **85.38 MiB** at second
1,793, including **56.88 MiB** classified as swapped or compressed in the
latter snapshot. The worker's cold tagged charge had been **70.52 MiB**.
The tagged category accounts for most of the excess above cold. All 161
passive host-pressure observations had the same system pressure level,
and the system swapout counter was unchanged. These counters do not
identify which guest pages account for the charge.

The raw trace, native summary, independent replay and PDF plot are in
`.build/dockair-balloon/workload-repeated-16k-300-300-1800/`. Both native
and replay checks followed PID 31122 with one process start time and a
private disk through all three cycles. The probe confirmed worker exit
after recovery. The gateway's runtime-selection source, installed stock
kernel and regular guest archive had identical hashes before and after.

To repeat, use the executable, kernel and guest from the full-workload
instructions above and a fresh output directory.

```sh
python3 runtime/balloon/benchmark.py "$probe" \
  --init .build/guest/memory-diagnostic.tar --kernel "$study/out/16k/Image" \
  --mode balloon --prewarm --init-readahead-kib 16 --footprint-detail \
  --cycle-idle-seconds 300,300,1800 --output .build/dockair-balloon/full-30min-repro
```

## Slim vmexec in the opt-in guest

DockAir rebuilt Apple's static arm64 `/sbin/vmexec` from Containerization
0.54.0 with the execution helper's Linux, cgroup and OCI dependencies.
The narrower link drops the registry client and guest gRPC server from
`vmexec`. The helper uses Apple's original `run` and `exec` sources and the
guest retains the published `vminitd.stock` binary. The reference is the executable
shipped by Apple. The local build uses Swift 6.3 release optimization and
a stripped static link. The compiler release matches Apple's build recipe,
although the ELF files record different LLD revisions. [Build manifest](../runtime/balloon/vmexec/Package.swift)

| Matched startup measurement | Published vmexec | Slim vmexec |
|---|---:|---:|
| Helper size on disk | 83.31 MiB | 56.28 MiB |
| Host worker before workload start | 66.80 MiB | 66.84 MiB |
| Helper file pages resident after workload start | 14.27 MiB | 10.31 MiB |
| Apple PID 1 file pages resident after workload start | 22.67 MiB | 22.67 MiB |
| Host worker after workload start | 85.87 MiB | 81.89 MiB |
| Host worker after guest cache drop | 86.47 MiB | 82.50 MiB |

The executable shrank by **27.03 MiB (32.44%)**. Startup touched **3.95 MiB**
fewer helper pages, and the worker was **3.98 MiB** smaller at the same
stage. Both workers started with zero helper pages resident. Dropping
guest caches brought the helper back to zero resident file pages in both.
The archive comparison found identical attributes and order for all 15
filesystem entries. Only the contents and size of `/sbin/vmexec`
changed. The guest configuration was identical.

The warm comparison used the published helper's preceding 30-minute run
on this Mac. The signed runtime, kernel, read-ahead, workload and ordinary
balloon policy matched. Both runs used private VZ workers and no imposed
host pressure. The published worker started cold at **84.86 MiB** and the
slim worker at **81.09 MiB**. Their two five-minute conditioning endpoints
were **130.95 / 96.22 MiB** and **181.84 / 217.06 MiB**, respectively.
All four conditioning bursts verified another 96 MiB after automatic
restoration. The third cycle therefore started with different host charges
despite an identical allocation schedule.

| Third cycle, host worker footprint | Published vmexec | Slim vmexec |
|---|---:|---:|
| First ten samples after release | 165.06 MiB | 279.20 MiB |
| 5 minutes | 131.61 MiB | 279.20 MiB |
| 10 minutes | 99.84 MiB | 279.20 MiB |
| 15 minutes | 99.63 MiB | 278.99 MiB |
| 20 minutes | 99.88 MiB | 254.02 MiB |
| 25 minutes | 99.80 MiB | 222.24 MiB |
| 30 minutes | **100.22 MiB** | **222.24 MiB** |
| Lowest ten-sample median at steady inflation | 99.63 MiB | 222.24 MiB |

The slim worker's first sustained drop of 16 MiB began at **18 min 35 s**.
It reached its lowest ten-sample median around **23 min 31 s** and held
**222.24 MiB** through the final five minutes. No sample during the long
hold reached its own cold baseline or the 25 MiB target. The closest
steady-inflation median across all three slim cycles was **181.84 MiB**,
in the first five-minute conditioning cycle.

At minute 10 the slim worker's macOS `App-Specific Tag 1` charge was
**264.39 MiB**, with zero reported as swapped or compressed. At second
1,793 it was **207.42 MiB**, including **135.84 MiB** swapped or compressed.
All 161 passive host-pressure samples recorded the same system pressure
level and the system swapout counter stayed flat. The guest's combined
direct-scan, swap and OOM counter increased between the second and third
idle windows. Its value stayed flat during the long hold. These two
runs measure host charges; one worker per helper cannot isolate the
helper's contribution to the **122.02 MiB** difference at minute 30.

The slim worker held **271 MiB of actual balloon pages** for the final
1,705 seconds. At 1,800.06 seconds the probe took its last sample, then
the guest verified another **96 MiB** allocation, the controller restored
its **384 MiB** allowance automatically, and Linux reported zero balloon
pages. All three slim recoveries recorded zero workload cgroup OOM events
or kills. The guest kernel logged zero page-allocation failures. The
private disk identified the same worker through all cycles, and the probe
confirmed the worker exited. Local startup summaries, the slim guest
archives, warm trace and comparison chart are in
`.build/dockair-balloon/vmexec-study/`. The regular guest archive, installed
stock kernel, published diagnostic archive and gateway runtime-selection
source had matching hashes before and after.

To reproduce the guest, build the [opt-in helper](../runtime/balloon/vmexec/README.md),
then use the same cached Apple image to package both diagnostic archives.
Run from the checkout with fresh benchmark output directories.

```sh
python3 guest/build-image.py --startup-detail --output .build/guest/published-study.tar
python3 guest/build-image.py --startup-detail --vmexec .build/vmexec-study/vmexec \
  --output .build/guest/slim-study.tar
```

For each archive, run the [startup probe](#reproducing-the-full-workload-and-startup-tests)
with the **16 KiB** kernel and `--init-readahead-kib 16`, then run the
[30-minute command](#thirty-minute-hold-on-one-full-workload-worker) with
the same kernel and archive. One worker per warm arm carries its own
allocation history from cold through both five-minute cycles, the long
hold, and recovery.

## Alternating published and slim vmexec on fresh workers

The reference runs ended at **100.22 MiB** with Apple's published helper and
**222.24 MiB** with the slim helper. The signed difference, slim minus
published, was **+122.02 MiB**. To see whether that difference repeats, the
series alternates the helpers in two consecutive pairs on the same Mac. Each
run uses a fresh private worker and starts after the preceding worker exits.
Each worker gets the same two five-minute conditioning cycles, 30-minute
hold, and subsequent 96 MiB recovery. The original pair is a reference and
is excluded from the new pair differences.

The endpoint is the median of the final ten one-second host footprint
samples before the last allocation. The lowest ten-sample median with a
constant positive balloon is a separate measure. Linux's actual balloon
size before and after the burst establishes whether an allocation exercised
recovery. The baseline, conditioning and third post-release footprint show
how much charge each worker already carried into its long hold.

| Fresh worker, in launch order | Cold | Start of long hold | 30-minute endpoint | Best ten at steady inflation | Actual balloon before final burst | Final 96 MiB recovery |
|---|---:|---:|---:|---:|---:|---|
| First published | 84.91 MiB | 195.88 MiB | 90.92 MiB | 90.84 MiB | 279 MiB | Passed |
| First slim | 81.10 MiB | 188.67 MiB | 89.50 MiB | 89.30 MiB | 96 MiB | Passed |
| Second published | 84.97 MiB | 179.27 MiB | 107.59 MiB | 107.59 MiB | 278 MiB | Passed |
| Second slim | 81.03 MiB | 208.78 MiB | 99.47 MiB | 99.47 MiB | 278 MiB | Passed |

The slim endpoint was **1.42 MiB lower** in the first pair and **8.125 MiB
lower** in the second. At the start of the long hold the slim worker was
7.20 MiB lower in pair one and 29.52 MiB higher in pair two. The two
published endpoints differed by **16.67 MiB**. The data show no repeat
of the original 122.02 MiB slim penalty. Two pairs from one Mac, both
with published first, are insufficient to estimate a general warm saving.

All four final allocations verified 96 MiB from confirmed balloon
inflation. Each restored the 384 MiB allowance automatically and Linux
reported zero balloon pages afterward. All twelve allocations, including
conditioning, passed with zero workload OOM events or kills. Nine began
with a positive balloon. The first slim worker's first conditioning burst
and the second published worker's two conditioning bursts began after
the controller had already restored the full allowance.

All four fresh workers met the proposed **95 MiB cold / 130 MiB warm**
checkpoints. None met the **25 MiB warm worker footprint** criterion.
Seven seconds before the final allocation, macOS reported **24.81, 28.95,
32.19 and 28.27 MiB** of dirty memory outside its swapped/compressed
subset in launch order. This secondary measure excludes clean pages and
the physical storage used by the compressor. The host-wide pressure
sampler recorded levels 1 and 2 during each long hold and zero new
system swapouts across its observations in those holds. The four run
directories, passive host counters, independent replay JSON and chart
are in `.build/dockair-balloon/vmexec-alternating/`.

The archived inputs use the same runtime and lean 16 KiB kernel for all
four runs. Each arm verifies its private init disk, process start token
and worker exit. To reproduce, use the [two diagnostic guest builds](#slim-vmexec-in-the-opt-in-guest)
and the signed runtime and kernel used in the [30-minute command](#thirty-minute-hold-on-one-full-workload-worker).
Run each command to completion before proceeding to the next arm.

```sh
for arm in 01-published 02-slim 03-published 04-slim; do
  helper=${arm#*-}
  python3 runtime/balloon/benchmark.py "$probe" \
    --init ".build/guest/$helper-study.tar" --kernel "$study/out/16k/Image" \
    --mode balloon --prewarm --init-readahead-kib 16 --footprint-detail \
    --cycle-idle-seconds 300,300,1800 --output ".build/dockair-balloon/fresh-series/$arm" || exit 1
done
```

## Thirty-minute hold with the promoted guest on stock Apple Container

On 2026-11-22 this worker finished 30 idle minutes at **256.47 MiB**,
**231.47 MiB above the 25 MiB target** and **72.43 MiB above its own cold
baseline**. The next 96 MiB allocation passed on the same running worker.

| Measurement | Worker physical footprint |
|---|---:|
| Cold, before staging the allocator | 184.04 MiB |
| 5, 10 and 15 minutes after the first allocation was released | 285.66 MiB |
| 20 and 25 minutes | 256.49 MiB |
| 30 minutes, immediately before recovery | **256.47 MiB** |

Each entry is a ten-sample median. At **15 min 46 s**, the host charge
fell by 29.17 MiB between consecutive samples. The lowest ten-sample
median was 256.47 MiB, first reached in the 1,520–1,529 s window.
The host observer recorded pressure level 1 in all 119 readings during
the hold and zero increase in the system swapout counter. The counters
do not identify which pages accounted for the drop.

This experiment uses the installed, signed Apple Container 1.7.1 runtime
and its shipped 4 KiB-page kernel. Only this container selects the promoted
16 KiB **init-disk read-ahead** guest. Its init and workload disks read
back 16 KiB and 8,192 KiB respectively. The workload is the same cached
Alpine 3.22 image used for the [cold comparison](IDLE_MEMORY_FEASIBILITY.md#init-disk-read-ahead-on-the-shipped-apple-runtime),
with one CPU, a 256 MiB workload limit and networking disabled.

The benchmark first samples the sleeping workload, then copies a small
allocator into the container. Each burst maps 96 MiB of anonymous memory,
writes a distinct deterministic byte pattern across the whole region,
reads it back for a SHA-256 check and unmaps it. The original workload
stays alive between bursts. The host starts its monotonic idle timer
after observing the first allocator exit and samples the VZ worker's
physical footprint once per second. The final idle sample precedes the
second allocation. The shipped Apple runtime provides its normal guest
memory allowance throughout. The earlier private balloon runs also
used a different kernel and a four-second allocation of repeated-character
strings. This run uses an AES-CTR byte stream and a one-second dwell.
[Reproduce the stock hold](../runtime/balloon/README.md#thirty-minute-hold-on-the-stock-apple-runtime)

Independent replay verified all 1,801 idle samples, with the final sample
1,800.003 s after the first allocator's observed exit. The recovery
started another 39 ms later. Its checksum matched across all 100,663,296
bytes, the allocator unmapped them and the workload cgroup recorded zero
OOM events or kills. The macOS worker PID (34398) and start token, private
init disk, guest boot ID and workload PID 1 start time all matched across
the two allocations. The worker exited after the test and the test container
was removed. Both the stock guest selection and the service's original
stopped state were verified afterward.

The native summary and per-second samples are in
`.build/stock-readahead/warm-30min/`. The independent replay, chart and
host-pressure observations are in `.build/stock-warm-audit/`.

## Remaining work toward 25 MiB

Apple's balloon request controls a guest memory allowance. The
[technical feasibility analysis](IDLE_MEMORY_FEASIBILITY.md) compares the
host charges in the one-process and full guests with the 25 MiB budget.

With one private 16 KiB-page Linux worker, the same 320 MiB balloon and
60-second dwell produced **43.34 MiB before the first allocation** and
**139.63 MiB after a verified 96 MiB allocation and release**. The worker's
untouched cold footprint was **37.77 MiB**. Both commanded restores
verified the next 96 MiB allocation. The guest recorded zero direct scans
or OOM kills. The same worker carried **96.28 MiB** more host charge
after releasing the allocation at the same actual balloon size.

The private startup probe also repeated the init-disk comparison using
Apple's shipped 4 KiB-page kernel and published helper. After the workload
started, the control measured **218.74 MiB** and the 16 KiB read-ahead
treatment measured **134.52 MiB**, a saving of **84.22 MiB**. Both used
the same diagnostic guest archive and private runtime executable. The
treatment read back the original 8,192 KiB setting and verified the new
value on the guest's init disk. The
[stock runtime comparison](IDLE_MEMORY_FEASIBILITY.md#init-disk-read-ahead-on-the-shipped-apple-runtime)
measures cold footprint and startup latency through the installed Apple service.

Even the smallest cold worker observed here used 36.55 MiB. Reducing the
boot allowance to 160 MiB did not reduce that baseline in the capacity
test. The repeated-cycle tests above measure the separate warm cost on a
live worker. Any change to guest startup or host reclamation must still
preserve the running guest and recover verified 96 MiB allocations.

Kiri’s single static guest supervisor motivated the slimmer helper experiment.
The [engine review](KIRI_ENGINE.md) describes its live balloon controller
and empty-engine shutdown.

The private probe used a separate diagnostic image. Its regular guest control
rebuilt to the original SHA-256, `a39d71b3bea3c6008d0560cdaa69a708ab621e877920686d6a9423fe1a414931`.
The stock kernel retained its original SHA-256, `98a1005f8cc395e99b85775b9dce2b239190520b102bf549f4225104dcd7f511`.
The experimental kernels and runtime were used only with private workers.


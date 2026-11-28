# Can a live DockAir worker reach 25 MiB?

**25 MiB remains an experimental target.** Apple's public Virtualization API permits a small guest memory configuration, but the 25 MiB criterion concerns the macOS footprint of one running VZ worker. The guest must preserve its workload for 30 idle minutes and automatically recover a verified 96 MiB allocation on that same worker. The smallest cold worker measured in the earlier one-process tests was **36.55 MiB**. Those observations leave the absolute minimum unknown. [Benchmark definition and one-process measurements](IDLE_MEMORY.md#same-worker-minimal-guest-results)

On this Mac, the installed framework reported **4 MiB** for `minimumAllowedMemorySize`. Apple defines that value as a limit on guest configuration. The host reserves virtual address space and backs pages as needed. Balloon inflation asks Linux to return pages, and the result depends on guest cooperation. Neither setting specifies a number of bytes to charge to the worker. Apple's footprint accounting also includes dirty pages that macOS compresses or swaps, at their original size. [Configuration minimum](https://developer.apple.com/documentation/virtualization/vzvirtualmachineconfiguration/minimumallowedmemorysize) · [Guest memory and host backing](https://developer.apple.com/documentation/virtualization/vzvirtualmachineconfiguration/memorysize) · [Balloon target](https://developer.apple.com/documentation/virtualization/vzvirtiotraditionalmemoryballoondevice/targetvirtualmachinememorysize) · [Host footprint accounting](https://developer.apple.com/documentation/xcode/analyzing-the-memory-usage-of-your-metal-app)

| macOS footprint snapshot | Whole worker | App-Specific Tag 1 | All other charges | Room for Tag 1 at 25 MiB if other charges hold |
|---|---:|---:|---:|---:|
| Lean 4 KiB kernel, one-process guest, cold | 36.55 MiB | 23.03 MiB | 13.52 MiB | 11.48 MiB |
| Lean 16 KiB kernel, one-process guest, best previous warm run | 84.23 MiB | 70.22 MiB | 14.02 MiB | 10.98 MiB |
| Full guest, original published-helper trial, second 1,793 | 100.22 MiB | 85.38 MiB | 14.84 MiB | 10.16 MiB |
| Full guest, original slim-helper trial, second 1,793 | 222.24 MiB | 207.42 MiB | 14.81 MiB | 10.19 MiB |

These are individual category snapshots. Each remaining budget is calculated before rounding, assuming that the other charges stay at their observed values. The simplest guest would need to shed another **11.55 MiB** even at that cold snapshot. In the full guest, slimming `vmexec` reduced the matched startup footprint by **3.98 MiB**. The warm retention problem was larger. A separate probe tracked **52.19 MiB** of a freed 96 MiB allocation into Linux's balloon while the host worker's charge stayed almost flat. [Full guest comparison](IDLE_MEMORY.md#slim-vmexec-in-the-opt-in-guest) · [Tracked guest pages](IDLE_MEMORY.md#which-freed-workload-pages-reached-the-balloon)

## What did the first 96 MiB allocation cost?

On a single private worker, the lean 16 KiB-page kernel and one-process guest started at **37.77 MiB**. The probe requested a 64 MiB guest allowance and waited for Linux to confirm **320 MiB of balloon pages**. It measured the worker for 60 seconds, restored the full 384 MiB allowance, then filled, verified and released a **96 MiB** mapping. The same worker repeated the inflation, hold and restore, then verified a second 96 MiB allocation.

| Identical inflation and 60-second dwell | Host worker, final ten-sample median | App-Specific Tag 1 at end | Minimum guest memory available |
|---|---:|---:|---:|
| Before first 96 MiB allocation | 43.34 MiB | 29.39 MiB | 30.52 MiB |
| After verified allocation and release | 139.63 MiB | 125.55 MiB | 31.94 MiB |

After the mapping was released, the host still charged **96.28 MiB more** than in the first inflated dwell. The tagged charge accounted for **96.16 MiB** of that difference. Each subsequent 96 MiB allocation passed after the probe commanded a restore and Linux confirmed an empty balloon. Linux recorded zero direct scans or OOM kills. The private disk and process start time identified one worker through its confirmed exit. This measures a one-process guest over one minute per dwell. The full DockAir acceptance test requires a running workload, 30 minutes of idle and automatic recovery. Raw data is in `.build/dockair-balloon/vmexec-alternating/minimal-preallocation/`. [Bare diagnostic protocol](../runtime/balloon/minimal/README.md#measure-inflation-before-the-first-workload-allocation) · [Full acceptance run](IDLE_MEMORY.md#thirty-minute-hold-on-one-full-workload-worker)

## Interpreting proposed production thresholds

All four fresh workers met the proposed **95 MiB cold** and **130 MiB
warm** footprint thresholds. Their non-swapped dirty bytes seven seconds
before the final burst ranged from **24.81 to 32.19 MiB**, all within the
proposed 40 MiB secondary target. The earlier slim worker exceeded both
warm thresholds. Use these numbers to evaluate repeatability on production
configurations. Keep **25 MiB of live worker footprint** as a research goal.
[Four-worker results](IDLE_MEMORY.md#alternating-published-and-slim-vmexec-on-fresh-workers)

The first published-helper repeat illustrates why the overhead budget can move. At second 150 macOS charged **6.55 MiB** to `Malloc Large`. That category disappeared by second 300. At second 1,793 the worker measured **90.92 MiB** with **6.11 MiB** outside `App-Specific Tag 1`. The snapshots establish the change in charge. They cannot identify a specific `madvise` call, determine which guest pages changed or establish a fixed VZ minimum. The original snapshots are in `.build/dockair-balloon/vmexec-alternating/01-published/`.

The proposed **95 MiB cold footprint**, **130 MiB 30-minute warm footprint**, and **40 MiB uncompressed dirty memory** are candidate engineering thresholds. The original published and slim runs met the cold threshold. Their 30-minute footprints were **100.22** and **222.24 MiB**. At second 1,793 their `Dirty − Swapped` values were **30.99** and **74.11 MiB**. The first published repeat measured **24.81 MiB** on that last measure while its footprint exceeded 90 MiB. This subtraction reports uncompressed dirty bytes. Total physical RAM use would also depend on the physical space occupied by compressed pages and resident clean pages. [Measured helper comparison](IDLE_MEMORY.md#slim-vmexec-in-the-opt-in-guest) · [Apple's footprint and resident-size definitions](https://developer.apple.com/documentation/xcode/analyzing-the-memory-usage-of-your-metal-app)

Performance and compatibility require separate measurements. The guest counter combines direct-scan pages, swap-in and swap-out pages, and OOM kills. A change of 832,243 in that aggregate gives neither a stall count nor a stall duration. A production evaluation could record Linux memory PSI stall time and workload latency alongside recovery correctness. The current balloon runtime is opt-in for workloads with no network. Adopting new production thresholds or promoting guest settings would be a separate roadmap decision. [Guest telemetry](../guest/memory_linux.go) · [Linux PSI](https://docs.kernel.org/accounting/psi.html) · [Runtime selection](../Sources/DockAirCore/Runtime.swift)

## Stock-kernel check of the proposed 130–135 MiB cold range

Two fresh private workers booted Apple's shipped Kata kernel (4 KiB guest pages), identical diagnostic init images with Apple's published helper, and the same private probe. The control left the init-disk queue untouched. The treatment read its default of **8,192 KiB** before setting **16 KiB** and verifying the readback. Neither Apple helper had any resident file pages at the pre-exec sample. The guest kept its full 384 MiB allowance with zero balloon pages at each measured stage.

| Matched startup measurement | Default read-ahead | 16 KiB read-ahead |
|---|---:|---:|
| Host worker after creating the guest | 154.24 MiB | 115.49 MiB |
| Host worker after starting the workload | 218.74 MiB | **134.52 MiB** |
| Guest file cache after starting the workload | 125.53 MiB | 41.46 MiB |
| `vminitd.stock` file pages after starting the workload | 61.09 MiB | 22.71 MiB |
| `vmexec` file pages after starting the workload | 60.01 MiB | 14.32 MiB |
| Host worker after the guest cache drop | 219.31 MiB | 135.33 MiB |

The **84.22 MiB** host reduction at workload startup agrees with the earlier **84.31 MiB** reduction on the lean 4 KiB-page kernel. The treatment falls in the proposed cold range for this private probe. The probe confirmed both workers exited and removed their private disks. Raw data is in `.build/dockair-balloon/vmexec-alternating/stock-kernel-startup-{control,16k}/`. [Startup diagnostic](../runtime/balloon/startup_detail.py) · [Earlier matched kernel results](IDLE_MEMORY.md#where-startup-memory-goes)

## Init-disk read-ahead on the shipped Apple runtime

The three-way comparison uses Apple's signed Container 1.7.1 runtime, its
shipped kernel and a cached Alpine 3.22 workload on one Mac. The Apple arm
omits `--init-image`. The other arms select the regular DockAir guest, built
with either kernel-selected or 16 KiB init-disk read-ahead. Both DockAir
images contain identical copies of Apple's `vminitd` and `vmexec`. Each
workload gets one CPU, a 256 MiB limit and a fresh, networkless VM.

After one priming boot per arm, the benchmark runs all six orderings of
the three arms. A unique marker from Alpine's first shell command supplies
the readiness timestamp. The host watches the workload log at 2 ms intervals
and measures both start-to-marker and create-to-marker with a monotonic
clock. The cold footprint for each VM is the median of ten macOS physical
footprint samples, one per second beginning one second after readiness.
The sampler identifies the VZ worker by its private init disk and process
start token, then confirms its exit before the next boot. The priming boots
warm the host filesystem caches, which remain enabled throughout the run.
[Native benchmark](../runtime/balloon/stock_readahead.py)

On 2026-11-22, all 18 measured workers booted the installed kernel and the
same Alpine root filesystem on an Apple M5 running macOS 27.2.1. The table gives the
median across six fresh workers per image, with the observed range in
parentheses.

| Init image and read-ahead | Cold VZ worker (MiB) | Start to first output (ms) | Create to first output (ms) |
|---|---:|---:|---:|
| Apple default, 8,192 KiB | 262.86 (262.77–263.31) | 476 (457–503) | 521 (492–545) |
| Previous opt-in guest, 8,192 KiB | 267.54 (267.20–267.94) | 468 (461–511) | 516 (500–552) |
| Opt-in guest, 16 KiB | **184.38 (184.12–184.47)** | 533 (492–584) | 569 (526–627) |

In the six matched blocks, 16 KiB saved **82.82–83.47 MiB** against the
previous opt-in guest, with a median saving of **83.29 MiB (31.1%)**.
Create-to-first-output was slower in five blocks. Its paired median increase
was **53.59 ms (10.4%)**, with individual differences from −26.78 to
+127.16 ms. Start-to-first-output added a paired median of **64.26 ms**.
Against the Apple default, the candidate saved a paired median of
**78.46 MiB** and added **44.08 ms** from create to first output. Each
paired difference compares the two boots within one block.

Every candidate boot logged and read back **8,192 → 16 KiB** on the
whole device backing the guest init root. Each workload disk retained
**8,192 KiB**. The earlier private probe predicted the size of the memory
saving closely. Its 130–135 MiB absolute cold range did not carry over to
the shipped service. The comparison covers startup with cached images on
one Mac. The [30-minute stock-runtime hold](IDLE_MEMORY.md#thirty-minute-hold-with-the-promoted-guest-on-stock-apple-container)
tracks the same promoted guest through two 96 MiB allocations on one worker.

After the 15 native cases and the direct guest file-event test passed,
the 16 KiB build became the regular opt-in guest. Its default build
reproduces the tested OCI archive (SHA-256
`62502bfe74644b3ac3eb39e13aaf811ecf371ff56e2fc3dc150ded746e39e00d`).
Apple's stock guest remains the default for DockAir.
[Network, published-port and Watch results](PHASE2.md#16-kib-init-disk-read-ahead-on-the-stock-runtime-2026-11-22)

To repeat the comparison with Apple Container started and Alpine 3.22
cached, build and load the two opt-in guests, then pass their printed
references to the benchmark. Use a fresh output directory for each run.

```sh
python3 guest/build-image.py --init-readahead-kib kernel --output .build/stock-control.tar
python3 guest/build-image.py --init-readahead-kib 16 --output .build/stock-16k.tar
container image load --input .build/stock-control.tar
container image load --input .build/stock-16k.tar
python3 runtime/balloon/stock_readahead.py \
  --control localhost/dockair/vminit:0.54.0-sync-e23c37a705ca \
  --candidate localhost/dockair/vminit:0.54.0-sync-a20f62b59e98 \
  --output .build/stock-readahead/repeat
```

The original run records all per-second readings, worker identities, boot
markers, workload queue readbacks, image snapshots and timings in
`.build/stock-readahead/native/runs.jsonl`.

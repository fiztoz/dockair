# Opt-in idle memory balloon

Build the experimental runtime for Apple Container 1.7.1 on an Apple Silicon Mac with the DockAir Swift dependencies resolved. The script copies a pinned Apple source archive into a fresh staging directory, applies the runtime overlay, uses Apple's committed dependency lock including Containerization 0.54.0, and signs the new executable with the virtualization entitlement. It prints the bundle path under `.build/dockair-balloon/`. Building and benchmarking require no service registration.

~~~sh
runtime/balloon/build.sh
~~~

Apple discovers the bundle as `container-runtime-dockair`. The directory name, executable name under `bin/`, and per-container Mach service label must agree. For deployment, the Apple API server's install prefix has a `libexec/container-plugins` directory for additional plugins. A running server caches its runtime plugin list. Activation on a shared server therefore requires arranging discovery at server startup. When the gateway has `DOCKAIR_BALLOON_RUNTIME=1`, it selects the experimental handler for newly created `--network none` workloads. Use `DOCKAIR_INIT_IMAGE` to select the combined guest image. Networked workloads and DNS/bridge helpers use Apple's stock runtime because vmnet requires compatible runtime and network-helper signing domains. See the [native signing-domain investigation](../../docs/NETWORK_BRIDGE_COLLISION.md#rebuilt-helper-blocker-resolved).

The opt-in runtime attaches one traditional virtio memory balloon before boot. It samples the workload's cgroup CPU, memory, swap and OOM counters and reads VM-wide available memory and reclaim activity from the init image on vsock port 4041. The stock kernel configuration disables PSI, so the guest reads direct scan, swap and OOM counters from `/proc/vmstat`. On a stock init image the required telemetry is absent and the workload retains its boot allowance.

After 30 seconds of quiet, the controller requests at most 32 MiB every five seconds. It leaves 25% of the workload limit available as burst headroom, bounded to 64–256 MiB, and deducts pending requests using the guest kernel’s current `nr_balloon_pages` count and actual page size. Linux can keep `MemTotal` fixed while the balloon grows. A CPU or memory increase, a guest pressure counter change, a workload pressure event or a sample older than three seconds restores the boot target. VZ handles restoration asynchronously. A workload can allocate faster than the sampler, so benchmark results apply to the measured workload and burst size.

## Verification

~~~sh
mkdir -p .build/dockair-balloon
swiftc runtime/balloon/IdleBalloonPolicy.swift runtime/balloon/verify-policy.swift -o .build/dockair-balloon/test-policy
.build/dockair-balloon/test-policy
~~~

Build the optional init image with `python3 guest/build-image.py`. Run the probe on a host with the Apple default kernel and the ARM64 Alpine 3.22 image cached. Pass the executable inside the bundle produced above.

~~~sh
python3 runtime/balloon/benchmark.py /absolute/path/to/container-runtime-dockair/bin/container-runtime-dockair
~~~

The probe uses fresh ext4 disks with no network interfaces and keeps each guest's image store independent of the system daemon. It runs the same 256 MiB workload first with the stock VZ configuration and then with the balloon. Each run warms memory, records 101 idle samples, and requires an approximately 96 MiB allocation burst to finish with zero cgroup OOM events. The adaptive run must demonstrate a lower idle target and restore the boot target after the burst.

The evidence files report the physical footprint of the macOS VZ worker through `proc_pid_rusage` and record the driver's footprint separately. The probe requires a new worker holding the private init disk, checks its process start time and verifies its exit after shutdown. The 25 MiB acceptance check compares the median of the last ten idle worker samples with 26,214,400 bytes. The requested guest memory size expresses guest allowance. Actual reclamation depends on the kernel, the workload and Virtualization.framework.

### Native results on November 21, 2026

On Apple Silicon with kernel `vmlinux-6.18.56-208-debug`, the corrected controller and guest image (archive SHA-256 `a39d71b3bea3c6008d0560cdaa69a708ab621e877920686d6a9423fe1a414931`) recorded a **266.1 MiB** last-ten median worker footprint and a **252.7 MiB** lowest sample. The earlier stock control with the same kernel and workload recorded a **315.0 MiB** median. The 25 MiB objective remains open.

At second 60, the corrected controller had requested a 160 MiB guest allowance and Linux reported 198.0 MiB of actual balloon pages. Guest direct reclaim then triggered restoration. After another idle dwell the guest held 64 MiB of balloon pages with 253.4 MiB available immediately before the burst. The 96 MiB allocation and integrity check succeeded, the controller restored its 384 MiB boot allowance, and the workload recorded zero OOM events and kills. The probe identified the VZ worker through its private disk and confirmed its exit. The raw corrected results on this checkout are under `.build/dockair-balloon/evidence.wbjr5zyn/`.

Use `--require-idle-goal` to make the measured 25 MiB target a pass/fail gate after the benchmark saves its evidence.

The follow-up investigation isolates the VZ worker's kernel-sized allocation
and tests how much host memory remains charged after guest pages are freed.
The standalone probe can record twelve same-worker cold samples with
`--prewarm`, a longer idle period with `--idle-seconds`, and macOS memory
categories with `--footprint-detail`. For repeated automatic recoveries on
one live VM, use `--mode balloon --prewarm --cycle-idle-seconds 300,300,600`.
Each duration is measured from the previous allocation process's exit. The
host records the final idle sample before letting the next burst begin.
Use `--steady-headroom` or `--compact`
to compare a different experimental balloon policy. The stock DockAir runtime
selection is unchanged. [Phase 2 memory investigation](../../docs/IDLE_MEMORY.md)

For the `vmexec` comparison, build the [slim static helper](vmexec/README.md)
and pass it to `guest/build-image.py --startup-detail --vmexec PATH --output ARCHIVE`.
Run with `--init ARCHIVE --init-readahead-kib 16 --prewarm` and
`--cycle-idle-seconds 300,300,1800` in balloon mode. [Published and slim helper measurements](../../docs/IDLE_MEMORY.md#slim-vmexec-in-the-opt-in-guest)

## Thirty-minute hold on the stock Apple runtime

Start Apple Container 1.7.1 with its shipped kernel, cache Alpine 3.22 and
load the [promoted 16 KiB guest](../../guest/README.md#init-disk-read-ahead).
Run from the repository root and select a fresh output directory.

```sh
mkdir -p .build/stock-readahead
GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -buildvcs=false -ldflags=-s \
  -o .build/stock-readahead/warm-allocation-arm64 runtime/balloon/workload/allocate_linux.go
caffeinate -i python3 runtime/balloon/stock_warm.py \
  --init localhost/dockair/vminit:0.54.0-sync-a20f62b59e98 \
  --helper .build/stock-readahead/warm-allocation-arm64 \
  --output .build/stock-readahead/warm-repeat
```

The benchmark creates one networkless Alpine workload with a 256 MiB limit.
After ten cold samples, the helper fills a 96 MiB anonymous mapping with
pseudorandom bytes, verifies its SHA-256 and unmaps it. For the next 1,800
seconds the host samples the worker's physical footprint once per second.
After the final sample, the helper repeats the allocation with different data.
The harness verifies the guest boot ID, workload PID 1's start time, worker
identity, disk and cgroup OOM counters through recovery. It removes its
container and confirms worker exit before writing `summary.json`.

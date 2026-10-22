# Upstream tracking

Snapshot taken 2026-10-21 from `gh api` against the upstream repositories and Docker's published API history; updated 2026-10-22 after the bump. DockAir 0.20.0 pins **apple/container 1.6.0** and **apple/containerization 0.52.1** (builder shim 0.13.2) and targets Apple Container 1.6.x only; the development host runs Apple Container 1.6.0. DockAir 0.19.0 is the 1.3.1 / 0.42.0 release. Items marked *unverified* were inferred from diffs or commit logs, not executed.

## Release status

| Project | Pinned | Latest | Notes |
| --- | --- | --- | --- |
| apple/container | **1.6.0** (2026-10-20) | **1.6.0** (2026-10-20) | Up to date. 1.4.0 was never released; 1.4.1 (2026-09-09) contained everything since 1.3.1. 1.5.0 released 2026-09-29. |
| apple/containerization | **0.52.1** | **0.53.0** (2026-10-20) | Tags only, no release notes. container 1.5.0 pins 0.47.0; 1.6.0 pins 0.52.1, which DockAir matches. |
| apple/container-builder-shim | **0.13.2** (default pinned by DockAir) | 0.13.2 (2026-10-15) | `.dockerignore` fix for non-ASCII patterns. |
| Docker Engine / CLI | API 1.41–1.45 served | Engine 29.9.2, API 1.56 | CLI 29.3+ negotiates down to a 1.40 minimum (29.0–29.2 required 1.44), so the 1.45 cap remains compatible. |

## Changes since 1.3.1 that matter to DockAir (now adopted)

- **Security (reason for the bump):** OCI image load following symlinks for `oci-layout`/`index.json` (GHSA-4587-w9mm-xxvh) and `UnixType` `sun_path` overflow (GHSA-rgqp-277h-gcwj) in 1.4.1; digest-pinned pulls not verified against the registry (GHSA-vgrw-36j7-r93w) and build-context symlink swap (GHSA-fqxg-rrf3-358v) in 1.6.0.
- **Duplex exec deadlock:** [containerization#933](https://github.com/apple/containerization/pull/933) "Fix socket forwarding hangs and shared I/O stalls" rewrites `IOPair` with resumable writes. First included in 0.47.0, therefore container 1.5.0+. Verified on the stock 1.6.0 guest with `examples/devcontainers/verify-exec-stream.mjs` (default, `--stress` and `--native --stress`; see [VERIFICATION.md](VERIFICATION.md)); the 0.42.0 patch tooling was removed. The 15-minute IDE soak was not re-run.
- **1.6.0 features:** `container commit` (export + OCI archive + load); native DNS aliases on network attachments (`AttachmentOptions.aliases`, `alias=` in `--network`), an analogue of Docker endpoint aliases that DockAir currently serves through its CoreDNS helper; `container build`/`builder` moved to CLI plugins; `ContainerClient.clean(id:)`.
- **Other fixes:** commands run when the image entrypoint is empty (1.5.0), container egress after localhost DNS changes (1.5.0), sparse image load and unreadable image-list entries (1.6.0).

## The 1.6.0 / 0.52.1 bump (done, DockAir 0.20.0)

The compare `1.3.1...1.6.0` is 59 commits. Public client changes are additive with defaults (`AttachmentOptions`, `NetworkClient.allocate` aliases) except `NetworkClient.lookup(hostname:) -> Attachment?` becoming `lookup(name:) -> NetworkMatch?`, which DockAir does not call. In Containerization, `LinuxContainer.Configuration` replaced `cpuOverhead`/`memoryOverhead` with `vm: VMResources`; DockAir does not import that product. Outcome of the planned work:

1. Done: `compatibleRuntimeVersion` accepts `1.6.x` only; the default vminit (`vminit:0.52.1`) and builder (`builder:0.13.2`) references are pinned for package consumers.
2. Done: workarounds re-checked against 1.6.0 sources. `xpcTransferStdio` and `signalNativeProcess` are still needed (XPC descriptor consumption and the integer-encoded `ClientProcess.kill` are unchanged); `useInit` is fixed upstream, and the explicit assignment is redundant but harmless.
3. Builds: the native suite has no build test; classic (`-q` included) and Buildx Docker-driver smoke builds passed on 1.6.0 after working around `container build --quiet` hanging ([#2387](https://github.com/apple/container/issues/2387)). The dedicated Buildx and Dev Containers build matrices were not re-run.
4. Done: guest-init patch and `scripts/build-guest-init.mjs` retired after the stock 1.6.0 guest passed the duplex stress.
5. Partly done: the fully enabled native matrix (build, Dev Containers, Testcontainers and Compose groups; 31 tests) passed concurrently in 110.6 s on 1.6.0 with the stock guest on 2026-10-22. Not re-run: the 15-minute IDE API soak and the Testcontainers/Compose example scenarios beyond the native suite.

## Still missing upstream (as of 1.6.0)

No public client API for post-create network connect/disconnect, pause/unpause, CPU/memory updates ([container#1867](https://github.com/apple/container/issues/1867)), an events stream ([#484](https://github.com/apple/container/issues/484)), OOM or last-exit status ([#1501](https://github.com/apple/container/issues/1501)). DockAir's emulations remain the only option for these. Build-cache usage and pruning also lack an upstream API: Apple's builder keeps its cache inside the builder VM, so `docker system df` reports an empty build cache and `docker builder prune` stays unimplemented. Native DNS aliases (1.6.0) are globally unique and resolved across all networks, so they cannot model Docker's per-network aliases; see [SERVICE_DNS.md](SERVICE_DNS.md). Apple's own `container image prune` still has an open bug where it can remove active infrastructure image aliases ([#2030](https://github.com/apple/container/issues/2030)); DockAir's image prune protects the configured and stock init/builder repositories independently.

## Already available on the pinned 1.6.0 client

`ContainerClient` exposes `stats(id:)` (memory usage/limit, CPU microseconds, network and block I/O bytes, process count), `export(id:archive:)`, `copyIn`/`copyOut` and `diskUsage(id:)`. `docker system df` uses `diskUsage(id:)` for container sizes and `ClientImage.calculateDiskUsage` for the image store. `docker stats` and `docker export` now use `stats(id:)` and `export(id:archive:)`; `docker commit` combines `export(id:archive:)` with a DockAir-built OCI layout loaded through the native image loader, modeled on Apple 1.6.0's own `container commit`, on the pinned client.

## Candidate work, in recommended order

1. ~~`docker stats` via `ContainerClient.stats`; CPU percentage requires sampling deltas.~~ Done: `GET /containers/{id}/stats` with a synthetic per-vCPU `system_cpu_usage` for the CLI's delta formula.
2. ~~`docker export` via `ContainerClient.export`.~~ Done: `GET /containers/{id}/export`, staged in a private workspace before streaming.
3. ~~Upgrade to container 1.6.0 / containerization 0.52.1 for the security fixes and #933.~~ Done in DockAir 0.20.0 (1.3.x is no longer accepted).
4. ~~`docker commit` via export plus an OCI layout loaded through the existing image-load path.~~ Done: `POST /commit` builds a one-layer OCI layout from the exported root filesystem and loads it through the native image loader.
5. Optional: native DNS aliases now that the bump is done; optional: `copyIn`/`copyOut` for archives of running containers.

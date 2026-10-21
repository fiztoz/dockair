# Upstream tracking

Snapshot taken 2026-10-21 from `gh api` against the upstream repositories and Docker's published API history. DockAir pins **apple/container 1.3.1** and **apple/containerization 0.42.0**; the development host runs Apple Container 1.3.1. Items marked *unverified* were inferred from diffs or commit logs, not executed.

## Release status

| Project | Pinned | Latest | Notes |
| --- | --- | --- | --- |
| apple/container | 1.3.1 (2026-08-29) | **1.6.0** (2026-10-20) | 1.4.0 was never released; 1.4.1 (2026-09-09) contains everything since 1.3.1. 1.5.0 released 2026-09-29. |
| apple/containerization | 0.42.0 | **0.53.0** (2026-10-20) | Tags only, no release notes. container 1.5.0 pins 0.47.0; 1.6.0 pins 0.52.1. |
| apple/container-builder-shim | 0.13.1 (via container) | 0.13.2 (2026-10-15) | `.dockerignore` fix for non-ASCII patterns. |
| Docker Engine / CLI | API 1.41–1.45 served | Engine 29.9.2, API 1.56 | CLI 29.3+ negotiates down to a 1.40 minimum (29.0–29.2 required 1.44), so the 1.45 cap remains compatible. |

## Changes since the pin that matter to DockAir

- **Security (reason to bump):** OCI image load following symlinks for `oci-layout`/`index.json` (GHSA-4587-w9mm-xxvh) and `UnixType` `sun_path` overflow (GHSA-rgqp-277h-gcwj) in 1.4.1; digest-pinned pulls not verified against the registry (GHSA-vgrw-36j7-r93w) and build-context symlink swap (GHSA-fqxg-rrf3-358v) in 1.6.0.
- **Duplex exec deadlock:** [containerization#933](https://github.com/apple/containerization/pull/933) "Fix socket forwarding hangs and shared I/O stalls" rewrites `IOPair` with resumable writes. First included in 0.47.0, therefore container 1.5.0+. DockAir's `containerization-0.42.0-io-backpressure.patch` may become unnecessary; *unverified* until `examples/devcontainers/verify-exec-stream.mjs` and the IDE soak pass on an unpatched guest.
- **1.6.0 features:** `container commit` (export + OCI archive + load); native DNS aliases on network attachments (`AttachmentOptions.aliases`, `alias=` in `--network`), an analogue of Docker endpoint aliases that DockAir currently serves through its CoreDNS helper; `container build`/`builder` moved to CLI plugins; `ContainerClient.clean(id:)`.
- **Other fixes:** commands run when the image entrypoint is empty (1.5.0), container egress after localhost DNS changes (1.5.0), sparse image load and unreadable image-list entries (1.6.0).

## Source compatibility of a 1.6.0 / 0.52.1 bump

The compare `1.3.1...1.6.0` is 59 commits. Public client changes are additive with defaults (`AttachmentOptions`, `NetworkClient.allocate` aliases) except `NetworkClient.lookup(hostname:) -> Attachment?` becoming `lookup(name:) -> NetworkMatch?`, which DockAir does not call. In Containerization, `LinuxContainer.Configuration` replaced `cpuOverhead`/`memoryOverhead` with `vm: VMResources`; DockAir does not import that product. Required work for a bump:

1. Widen `compatibleRuntimeVersion` in `Sources/DockAirCore/Runtime.swift` (currently `1.3.x` only) and the default vminit reference.
2. Re-verify the 1.3.1 workarounds (`xpcTransferStdio`, `signalNativeProcess`, `useInit`); the diff does not touch them, so they are probably still needed (*unverified*).
3. Re-verify classic and Buildx builds now that the builder is a plugin executable.
4. Retarget or retire the guest-init patch and `scripts/build-guest-init.mjs`.
5. Re-run the full native matrix (`make test-native`, Dev Containers, Testcontainers, Compose). This requires installing the matching Apple Container release on the host.

## Still missing upstream (as of 1.6.0)

No public client API for post-create network connect/disconnect, pause/unpause, CPU/memory updates ([container#1867](https://github.com/apple/container/issues/1867)), an events stream ([#484](https://github.com/apple/container/issues/484)), OOM or last-exit status ([#1501](https://github.com/apple/container/issues/1501)). DockAir's emulations remain the only option for these. Apple's own `container image prune` still has an open bug where it can remove active infrastructure image aliases ([#2030](https://github.com/apple/container/issues/2030)); DockAir's image prune protects the configured and stock init/builder repositories independently.

## Already available on the pinned 1.3.1 client

`ContainerClient` exposes `stats(id:)` (memory usage/limit, CPU microseconds, network and block I/O bytes, process count), `export(id:archive:)`, `copyIn`/`copyOut` and `diskUsage(id:)`. `docker stats` and `docker export` now use `stats(id:)` and `export(id:archive:)`; `docker commit` combines `export(id:archive:)` with a DockAir-built OCI layout loaded through the native image loader, modeled on Apple 1.6.0's own `container commit`, without changing the pin.

## Candidate work, in recommended order

1. ~~`docker stats` via `ContainerClient.stats`; CPU percentage requires sampling deltas.~~ Done: `GET /containers/{id}/stats` with a synthetic per-vCPU `system_cpu_usage` for the CLI's delta formula.
2. ~~`docker export` via `ContainerClient.export`.~~ Done: `GET /containers/{id}/export`, staged in a private workspace before streaming.
3. Upgrade to container 1.6.0 / containerization 0.52.1 for the security fixes and #933, after installing 1.6.0 on a test host.
4. ~~`docker commit` via export plus an OCI layout loaded through the existing image-load path.~~ Done: `POST /commit` builds a one-layer OCI layout from the exported root filesystem and loads it through the native image loader.
5. Optional: native DNS aliases after the bump; optional: `copyIn`/`copyOut` for archives of running containers.

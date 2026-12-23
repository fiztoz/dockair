# Upstream tracking

DockAir 0.22.0 pins **apple/container 1.8.0** and **apple/containerization 0.60.1** (builder shim 0.13.3) and targets Apple Container 1.8.x only. The Apple pins were checked on 2026-12-22. DockAir 0.21.0 uses 1.7.1 / 0.54.0; earlier checks below are historical. Items marked *unverified* are based on source or commit history, not execution.

## Release status

| Project | Pinned | Upstream at last check | Notes |
| --- | --- | --- | --- |
| apple/container | **1.8.0** (2026-12-15) | **1.8.0** | Signed CLI and service tested on Apple Silicon. |
| apple/containerization | **0.60.1** | **0.60.1** (in container 1.8.0) | The gateway and isolated pod supervisor match Apple's SDK pin. |
| apple/container-builder-shim | **0.13.3** (default pinned by DockAir) | 0.13.3 (tag) | Versions are tags; the GitHub release list stops at 0.8.0. |
| Docker Engine / CLI | API 1.41–1.45 served | Engine 29.9.3 (29.10.0-rc.1 pre-release), API 1.56 | CLI 29.9.3 negotiates down to 1.45 against DockAir; the 1.45 cap remains compatible. |

## Apple Container 1.8.0 (adopted in source)

The [1.8.0 release](https://github.com/apple/container/releases/tag/1.8.0) fixes a world-readable cluster-admin kubeconfig (GHSA-wjrx-pwwp-2xw3), handles empty configs and adds a legacy iptables fallback for node setup. It also contains security fixes outside Kubernetes. In the [1.7.1 to 1.8.0 source comparison](https://github.com/apple/container/compare/1.7.1...1.8.0), the cluster commands, default node image and image-sharing switch are unchanged. The relevant changes are in `Sources/ContainerCluster/Support/ClusterHelper+Kubeconfig.swift` and `Provisioners/LinuxNodeProvisioner.swift`.

The Swift/XPC adapter and setup checks now require 1.8.x. `runtimeImagePinsMatchSDKDefaults` checks that the SDK's defaults match the fallback images (`vminit:0.60.1`, `builder:0.13.3`). The bridge and terminal workarounds remain: the XPC descriptor serializer is unchanged and the bundle change copies a resolved kernel file rather than a symlink, not a new disk layout. Containerization's new single-reference load overload does not replace the existing multi-root load path, which still shares an ingest directory. [Native migration checks](VERIFICATION.md#apple-container-180-migration) cover this path and the [Kubernetes verifier](KUBERNETES.md).

## Changes since 1.6.0 that matter to DockAir (1.7.1, adopted)

The compare `1.6.0...1.7.1` is 28 commits and 157 files; most are cluster/Kubernetes, plugin and build work that DockAir does not use. DockAir compiled against 1.7.1 and 0.54.0 without source changes.

- **Signals:** since 1.6.1, `ClientProcess.kill` sends a Linux signal name ([#1778](https://github.com/apple/container/pull/1778)), the encoding DockAir's `signalNativeProcess` already sent; signals also reach container processes correctly ([#2276](https://github.com/apple/container/pull/2276)).
- **Resource validation:** container configuration now rejects CPU counts outside 1…host cores and memory below 200 MiB (client `Parser` and server create). DockAir applies Apple's validators in create validation, so such requests return `400` before ports, volumes or DNS state are created.
- **Platform resolution:** `Utility.containerConfigFromFlags` derives the platform from the image's runnable platforms when none is requested, falling back to the host architecture (`PlatformResolver`). It reads the local image index first, which widens an existing race when another client re-tags the same image concurrently (see below).
- **DNS defaults:** `config.toml` can set default nameservers, search domains and options, applied when a create passes none. Service-DNS workloads mount their own `resolv.conf` and are unaffected.
- **Other:** builder shim 0.13.3, recommended kernel kata 4.3.1, `container stats` reports `cpuUtilization` (DockAir derives CPU% itself), and the stock vminit/builder tags are compiled into the Swift package defaults.

## The 1.7.1 / 0.54.0 bump (done, DockAir 0.21.0)

1. Done: `compatibleRuntimeVersion` accepts `1.7.x` only; the vminit (`vminit:0.54.0`) and builder (`builder:0.13.3`) pins are updated. A probe built as a package consumer showed that 1.7.1's defaults already resolve to these tags, so DockAir's replacement only affects configurations that still name `vminit:latest` or `builder:0.0.0`.
2. Done: workarounds re-checked against 1.7.1 sources. `xpcTransferStdio` is still needed (`XPCMessage.swift` is byte-identical to 1.6.0 and still closes transferred descriptors); `signalNativeProcess` now matches upstream's encoding and remains for processes held only by ID; `Bundle.swift` is byte-identical, so stopped-container archives keep their layout checks; `useInit` remains redundant.
3. Native verification: with the 1.6.0 certification flags (`DOCKAIR_TEST_BUILD`, `DOCKAIR_TEST_DEVCONTAINERS` and `DOCKAIR_TEST_TESTCONTAINERS`), the native matrix passed concurrently on 2026-11-08: 30 tests passed and 9 opt-in tests were skipped, in 122.9 s, on the stock 1.7.1 guest and kata 4.3.1 kernel. Each opt-in test (container list, size and filter tests, image save/history and the short-run stress) also passed on 1.7.1. With every opt-in plus `DOCKAIR_TEST_STRESS=1` running together (39 tests), two runs failed 8 and 4 tests: five were the tag race in item 4; the rest were concurrent Dev Containers/Compose builds failing together with BuildKit's `no such job`, and one short-run teardown `503`. BuildKit 0.34.1 waits 6 s for a solve to register before reporting `no such job`; whether builder contention or DockAir's session proxy delays it is *unverified*. Every failed test passed on rerun. The duplex exec stress (`verify-exec-stream.mjs` default, `--stress` and `--native --stress`) stayed exact.
4. Fixed: pulls that move a tag while another client creates from it failed creation with Apple's `invalidState: descriptor mismatch` (the image store compares a listed descriptor with the tag's current one, in config building and again in the server's snapshot step). The same check exists in 1.6.0; 1.7.1's extra platform lookup widens the window. DockAir now re-resolves image lookups and creates up to eight times, and native tests no longer refresh shared tags. Concurrent BuildKit builds also failed with `no such job`: DockAir forwarded `Control.Status` and gateway bridge calls before its rewritten `Control.Solve`, and BuildKit registers a job only after resolving the Solve's session. DockAir now orders those calls after their Solve and retries `no such job` while it runs. See [VERIFICATION.md](VERIFICATION.md).
5. The 15-minute IDE API soak passed on 2026-11-16 (37 clean saves, two gateway outages, 512 MiB, stock guest), and so did the manual five-stage editor check (2 GiB). Not re-run: the manual Buildx/Compose/Dev Containers matrices and the Testcontainers/Compose example scenarios beyond the native suite.

## Changes since 1.3.1 that matter to DockAir (adopted in 0.20.0)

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

## Still missing upstream (as of 1.8.0)

No public client API for post-create network connect/disconnect, pause/unpause, CPU/memory updates ([container#1867](https://github.com/apple/container/issues/1867)), an events stream ([#484](https://github.com/apple/container/issues/484)), OOM or last-exit status ([#1501](https://github.com/apple/container/issues/1501)); all three issues were still open on 2026-11-08. DockAir's emulations remain the only option for these. Apple has no build-cache API either; DockAir reports and prunes the builder VM's cache through the `buildctl` that Apple's builder image ships. Native DNS aliases (1.6.0) are globally unique and resolved across all networks, so they cannot model Docker's per-network aliases; see [SERVICE_DNS.md](SERVICE_DNS.md). Apple's own `container image prune` still has an open bug where it can remove active infrastructure image aliases ([#2030](https://github.com/apple/container/issues/2030)); DockAir's image prune protects the configured and stock init/builder repositories independently.

`ImageStore.load` fails with `NSCocoaErrorDomain 516` ("an item with the same name already exists") when two descriptors of one `index.json` reach a blob that is already stored. Two tags of one image are enough, as in `container image save` of both followed by `container image load`. Reported as [containerization#1017](https://github.com/apple/containerization/issues/1017) on 2026-11-15; `main` (706cb51) still had the same code. DockAir works around it for classic and OCI `docker load` and for multi-tag BuildKit builds: it loads one image per native call and applies the other names by tag (`loadOneImagePerCall`). Once a fixed containerization release is pinned, the split can go back to one native load per archive; re-check the issue at each upgrade.

`ClientImage.get`, which most client calls and CLI commands use to resolve a name, first matches the `com.apple.containerization.image.name` annotation and only then the stored reference. `load` leaves that annotation on an image and `tag` copies it. On 1.8.0, after `container image save` and `load` of `registry/app:one`, `tag` to a second name, `delete` of the first and `tag` of an unrelated image as `registry/app:one`, `container run registry/app:one` ran the old image and `container image delete registry/app:one` deleted the second name instead. Not reported upstream yet. DockAir resolves names itself (`storedImage`) and refuses a create for which `Utility.containerConfigFromFlags` would pick another image.

`ImageStore.save` fails with `content with digest … not found` for an image pulled for one platform, because the stored index still lists the others. On 1.8.0, `container image save redis:7-alpine` fails this way unless `--platform linux/arm64` is given, and that rewrites the index, so the reloaded image has another ID. `load` already tolerates such gaps. Not reported upstream yet. DockAir writes `docker save` archives itself (`archiveStoredImages`).

`Parser.labels` splits each `key=value` with `split(separator: "=", maxSplits: 2)`, so a value containing `=` yields three parts and fails with `invalid label format`, and an empty value is dropped (related: [#2013](https://github.com/apple/container/issues/2013)). Docker image labels often contain `=` (Portainer's `com.docker.desktop.extension.api.version=>= 0.2.2`), and Moby merges image labels into each container's. DockAir passes no labels through the parser and sets `ContainerConfiguration.labels` directly.

A cluster node that boots again gets a new address, and the 1.8.0 node entrypoint (`ClusterHelper.swift`) rewrites the old one in `/etc/kubernetes` and the kubelet's flags. It misses the API server address in the `kube-proxy` ConfigMap. kube-proxy then logs `dial tcp <old address>:6443: connect: no route to host` and programs no Service rules, so ClusterIP Services and cluster DNS stay down while `/readyz` answers `ok`. No Apple command starts a stopped node yet, so only direct API clients see this. Not reported upstream yet. `dockair k8s start` stores `127.0.0.1` instead.

## Already available on the pinned 1.8.0 client

`ContainerClient` exposes `stats(id:)` (memory usage/limit, CPU microseconds, network and block I/O bytes, process count), `export(id:archive:)`, `copyIn`/`copyOut` and `diskUsage(id:)`. `docker system df` uses `diskUsage(id:)` for container sizes and `ClientImage.calculateDiskUsage` for the image store. `docker stats` and `docker export` now use `stats(id:)` and `export(id:archive:)`; `docker commit` combines `export(id:archive:)` with a DockAir-built OCI layout loaded through the native image loader, modeled on Apple 1.6.0's own `container commit`, on the pinned client.

## Candidate work, in recommended order

1. ~~`docker stats` via `ContainerClient.stats`; CPU percentage requires sampling deltas.~~ Done: `GET /containers/{id}/stats` with a synthetic per-vCPU `system_cpu_usage` for the CLI's delta formula.
2. ~~`docker export` via `ContainerClient.export`.~~ Done: `GET /containers/{id}/export`, staged in a private workspace before streaming.
3. ~~Upgrade to container 1.6.0 / containerization 0.52.1 for the security fixes and #933.~~ Done in DockAir 0.20.0 (1.3.x is no longer accepted).
4. ~~`docker commit` via export plus an OCI layout loaded through the existing image-load path.~~ Done: `POST /commit` builds a one-layer OCI layout from the exported root filesystem and loads it through the native image loader.
5. ~~Upgrade to container 1.7.1 / containerization 0.54.0.~~ Done in DockAir 0.21.0 (1.6.x is no longer accepted).
6. ~~Retry container creation on Apple's `descriptor mismatch` and stop native tests from moving shared tags.~~ Done, together with BuildKit Status/bridge ordering.
7. ~~Build-cache usage and pruning.~~ Done through the builder image's `buildctl`: `docker system df` build cache and `POST /build/prune`.
8. Optional: native DNS aliases; optional: `copyIn`/`copyOut` for archives of running containers.

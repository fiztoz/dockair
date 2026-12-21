# Phase 2: single-gateway daily-development baseline

> Before macOS 27.3 the CLI gateway anchors the built-in bridge by default.
> Managed networks keep their service DNS helpers across workload stops on all hosts,
> including secondary-only attachments. On affected hosts a bridge can be reused if an
> independent native client reattaches to an empty network. The Phase 2 profile
> covers a single gateway. A separate native test verifies two DockAir gateways
> sharing the built-in bridge across an owner restart and opt-out.
> [Bridge reuse and recovery](NETWORK_BRIDGE_COLLISION.md#two-dockair-gateways-sharing-the-built-in-bridge)

## Current Phase 2 priorities

**Run an upstream application.** Plausible Analytics persisted a site and
pageview on stock Apple Container with an ext4 log volume. Authentik's worker
ran as UID 1000 on a shared Mac data directory with the opt-in ownership-aware
guest. Docker Compose and DockAir Compose both qualified across fresh VMs.
[Plausible setup](COMPOSE.md#real-world-stacks-2026-11-16) · [Authentik verification](VERIFICATION.md#authentik-and-linux-ownership-across-two-vms)

**Scale a running service.** A signed release scaled an existing single-replica
web service to three on stock Apple Container. The original guest kept its
ID, boot and host port. The peer resolved all three addresses. A running
Watch initialized the third guest before the next host edit. Each replica
retained its own cache when the configuration changed. Stop and start
resumed both remaining guests after a gateway restart.
[Scale a service](COMPOSE.md#scale-a-service)

**Mount a live backup sidecar.** A targeted Redis start chose shared
storage for the named volume it would later share with a second service.
The backup VM verified the RDB checksum through a read-only mount while
Redis kept running. The one-shot SQLite migration and PostgreSQL's Linux
ownership checks also passed. [Volume selection](COMPOSE.md#share-a-named-volume-between-running-services)

**Run the four-service Opossum example with DockAir.** On stock Apple Container
1.7.1 the signed CLI started Nginx, Python, PostgreSQL and Redis twice with
different container IDs. Service DNS and loopback HTTP worked in both
generations. An incorrect database password was rejected. Both stores retained
their test data through recreation, and teardown returned the native inventory
to baseline. Upstream Opossum 1.1.0 also passed the four-service ingress check in 13.378 seconds with the default bridge anchored and macOS resolving `dockair.test` through Apple’s DNS server. [Run the example](../examples/compose-opossum/README.md) · [Reproduce the native test](COMPOSE.md#nginx-python-postgresql-and-redis)

**Use files for service configuration and build secrets.** DockAir Compose
mounts local files read-only into the services granted access. Developers
can keep a host file private and explicitly grant its contents to the whole
service. Build-only grants are available to the selected BuildKit steps.
The checked workflows cover rotation, failed builds and image contents.
[Service file grants](COMPOSE.md#mount-a-local-config-or-secret-file) · [Build file grants](COMPOSE.md#use-a-file-only-during-a-build)

**Give a service a fixed container name.** The signed DockAir Compose CLI
and gateway started a service with `container_name` on a stock project
bridge. A peer resolved both its service key and its explicit name to
`192.168.65.3`. Repeating `up` preserved both IDs. An environment change
replaced the backend at `192.168.65.5`. Both names resolved to that
address and the peer retained its ID. `down` restored the starting
inventory. [Compose naming](COMPOSE.md#dockair-compose-cli)

**Keep Linux dependencies separate from the Mac checkout.** A target-only Compose volume
at `/app/node_modules` mounts over the workspace bind at `/app`. On the stock runtime it
retained its contents and identity when an environment edit replaced the container.
`down --volumes` removed the attached anonymous disk. [Workspace volumes](COMPOSE.md#dockair-compose-cli)

**Start a project with local overrides and optional services.** The stock-runtime checkout test
merged two project layers, applied interpolation files in order and picked up a host file from
the project directory. Starting a profiled service by name brought up its dependency. Activating
another profile kept the existing containers running. [Project flags and examples](COMPOSE.md#dockair-compose-cli)

**Pause a service and resume the same container.** `dockair compose stop reader` stopped a
profile-only service while its dependency kept running. A subsequent `up` restored the reader
with its writable file and shared volume intact. [Stop and resume services](COMPOSE.md#stop-and-resume-services)

**Apply an environment edit without stopping the stack.** The release CLI replaced an image-only
HTTP service on its original loopback port while its sibling kept the same container and the shared
volume kept its contents. When the replacement image was missing, the original app still served
requests. A further unchanged `up` kept both container IDs. [Apply a configuration change](COMPOSE.md#apply-a-service-configuration-change)

**Build one image tag for both Linux architectures.** DockAir Compose now
accepts `build.platforms: [linux/amd64, linux/arm64]`. The native test built
the index once, removed the Dockerfile and started two services with
`--no-build`. Each executed its requested architecture and exited zero.
[Compose example and reproduction](COMPOSE.md#build-one-tag-for-arm64-and-amd64)

**Run migrations before app startup.** With `service_completed_successfully`, an
invalid migration exited 1 and the dependent app stayed down. After the SQL was
corrected, the app served the committed row over its published port. Repeating
`up -d` reran the migration in the same container and kept the same running
app, volume and port. The stock native case passed in 19.247 s.
[Migration project](../examples/compose-migration/compose.yaml) · [Compose usage](COMPOSE.md#dockair-compose-cli)

**Reach a service from the Mac.** The opt-in host DNS listener resolves
`<service>.<project>.dockair.test` to the running guest's IPv4 address. A Mac
client queried the listener over UDP and TCP and fetched the app's HTTP
response from guest port 8080 with zero published ports. The test tore down
the DockAir Compose project and recreated it through standard Docker Compose.
With the split resolver temporarily installed, ordinary macOS `curl` reached
both services by name. After final teardown, `getaddrinfo` returned `ENOTFOUND`.
[Mac DNS setup and tests](SERVICE_DNS.md#resolve-a-service-from-the-mac)

**DockAir Compose Watch runs on the stock guest.** Run `dockair compose watch` in a project
with `develop.watch` rules. The example's HTTP response reflected an ordinary edit,
an atomic save, a rename and a deletion through Linux inotify. The same unprivileged
app ran a hook as UID 1000 and reloaded its configuration on restart. Ctrl-C left it
serving requests. Reattaching with `watch --no-up app` delivered another edit to the
same container and port. [Run the example](COMPOSE.md#watch-a-local-project)

**Dockerfile checkout passed on the stock guest.** DockAir built a missing service image,
waited for the health check and served its baked file on a published loopback port.
With a required build input deleted, ordinary `up` kept the cached app and a forced build
reported the missing file. The original container and port still served the original content.
After the file was restored with new content, a forced build served the edit. A standalone
build also started successfully with `up --no-build` after its input was removed again.
The 61.54-second native test restored the full resource inventory.
[Run the checkout example](COMPOSE.md#build-from-a-checkout)

**Memory characterization is complete for this stack.** DockAir keeps stock Apple
Container as its default. The optional 16 KiB guest saved a paired median of 83.29 MiB at
cold start and added 53.59 ms to workload readiness. The same worker completed a
second 96 MiB allocation after 30 minutes idle. Phase 2 uses these measurements as a
regression baseline. The 25 MiB figure is deferred research.
[Cold memory and startup](IDLE_MEMORY_FEASIBILITY.md#init-disk-read-ahead-on-the-shipped-apple-runtime) · [Warm worker and recovery](IDLE_MEMORY.md#thirty-minute-hold-with-the-promoted-guest-on-stock-apple-container)

**Vite hot reload passed.** DockAir's Compose engine started Vite 7.3.8
in Node 22 Alpine on the stock runtime with the opt-in guest. An atomic save
on macOS triggered a JavaScript HMR WebSocket update. An open Edge 158
tab displayed the new heading in 80.6 ms and kept its original document.
The container kept its start time and guest boot ID. Repeating `up`
preserved the assigned loopback port. Evidence is in
`.build/vite-hmr/native-compose.log`. Two earlier runs started through
`docker create` observed the DOM change in 29 and 76 ms. All 15 native
developer-profile cases also passed.
[Current Compose support](COMPOSE.md)

**Nodemon and Next.js passed on the opt-in mirror.** The same DockAir Compose
fixture ran all three frameworks on Apple's stock runtime with Node 22 Alpine.
Each test atomically saved a source file on macOS and observed the running app
through its published loopback port.

| Framework | Observed latency | What survived the edit |
|---|---:|---|
| Nodemon 3.1.14 | 1.210 s to updated HTTP | Node child PID 17 changed to 27. The container and Linux boot ID stayed the same. |
| Next.js 16.4.6, webpack Pages Router | 282.1 ms to updated heading | The open Edge tab kept its document and React counter at 1. A second click advanced it to 2. |
| Vite 7.3.8 | 75.0 ms to updated heading | The open tab received the JavaScript update over its HMR WebSocket and kept its document. |

These are single-run observations, including the verifier's observation time.
The Next.js example allows the published `127.0.0.1` dev origin. Each workload
kept its container start time and Linux boot ID, and a second Compose `up`
kept its published port. Local evidence is in `.build/vite-hmr/` under
`nodemon-native.log`, `next-verified.log` and `vite-verified.log`.
[Run the three framework checks](../examples/vite-hmr/README.md#verify-automatically)

## Run

```sh
make test-phase2
```

With Apple Container already running and the required images cached, no extra
variables are needed. The default init image is
`ghcr.io/apple/containerization/vminit:0.54.0`; `DOCKAIR_INIT_IMAGE` can select
another image explicitly. The runner checks required tools, versions and cached
images before starting VMs. It does not install or pull anything, prune builds,
change a shared builder, edit global Docker configuration, or change services.
A DNS check may resolve `example.com` and therefore require network access.

The runner compiles Swift tests locally, uses private configuration and a private
Compose plugin link, and executes named cases serially. Host Python 3 (standard
library only) validates each pass's Swift xUnit report: exactly one expected,
unskipped, successful test must have executed. Missing, zero-test or skipped
reports fail even when Swift exits zero. It is fail-fast. If a
baseline exists, failure still triggers a read-only postflight inventory check
and preserves the original failure exit status. On a failed guard or
cancellation, the private 0700 baseline directory is retained for investigation;
there is no automatic global cleanup. A missing baseline means there is nothing
to compare, so no postflight guard can establish preservation.

## Covered native cases

The profile runs these 15 cases, plus SDK inventory preflight and postflight:

1. `nativeSupervisionAndCompose` — Compose supervision and health.
2. `nativeServiceDNSAndCompose` — Compose service DNS.
3. `nativeMultipleNetworksAndCompose` — Compose multiple networks.
4. `nativeGatewayRestartRecovery` — gateway crash/restart recovery.
5. `nativeServiceDNSResolverFileRecovery` — resolver-file recovery.
6. `nativeDockerLinuxVolumes` — ext4 persistence.
7. `nativeComposeWatch` — nonroot Compose Watch.
8. `nativePublishedPortSurvivesOtherNetworkLifecycle` — published HTTP across
   two other network/client/helper lifecycles on the same gateway.
9. `nativeArchiveOwnershipKeepsIncomingIDsWithoutConfiguredUser`.
10. `nativeArchiveOwnershipOverridesIncomingIDsWithConfiguredNumericUser`.
11. `nativeArchiveOwnershipResolvesNamedUserFromWorkloadPasswd`.
12. `nativeArchiveOwnershipReadsStoppedTargetPasswdNotHelperImage`.
13. `nativeArchiveOwnershipLeavesExistingDestinationParentAlone`.
14. `nativeComposeStack` — build-free web app + PostgreSQL + Redis stack.
15. `nativeAnchoredDefaultNetworkPreservesDNSAndPublishedPort` — peer DNS and published HTTP with the default bridge anchored.

Watch covers edit, create, delete, rename and atomic save (ignore the temporary
file, then rename), ignored paths, and nested transfer verified by explicit guest
reads. Its application uses flat, nonrecursive inotify; the test also verifies a
guest-generated event and no host per-request polling. It covers sync+restart
in the same container with a new boot, and replacement of the private gateway
while the Watch process survives.

For archive copies, `copyUIDGID=true` preserves incoming IDs when `Config.User`
is absent. Numeric or named `Config.User` overrides them using the workload's
account database, including for a stopped target. Host staging is sanitized;
there is no host `chown`. Compose 5.7 had returned UID 501 before the fix.
The existing `no-same-owner` behavior for false/default remains an explicit
Docker deviation. Implicit new parents are root-owned: precreate writable nested
directories when a nonroot workload needs them.

The [stack](../examples/compose-stack/README.md) starts PostgreSQL and Redis on
ext4 volumes and a nonroot app gated on both health checks, all from cached
images on one project network. Compose Watch `sync` delivers the app's code and
SQL migrations; its inotify dev server reloads the worker and applies each
migration once without a container restart, because Compose 5.7.0's initial
sync never restarts a service. The case covers writes through service DNS,
Redis caching, a code edit, a new migration, `restart app`, private gateway
replacement while the stack and Watch run, persistence of both stores across
`down`/`up`, and `down --volumes`. Its fixture also requires an unchanged
native inventory, and the Compose Watch case now uses the same fixture.

## Verified evidence and inventory

On November 22, all 15 cases and both inventory checks passed on stock Apple Container 1.7.1 with stock vminit 0.54.0. The run included Compose Watch, DNS, recovery of published ports and the web app with PostgreSQL and Redis. Postflight matched the starting inventory of one container, one network, zero volumes and 40 image references. The full local transcript is `.build/phase2-developer-validation.log`.

`.build/temp/compose-stack-phase2-profile.log` records a successful
`make test-phase2` on 2026-11-13: all 14 native cases and SDK pre/postflight
passed in 370 s using stock vminit 0.54.0; `nativeComposeStack` took 41.6 s.
The earlier 13-case pass is `.build/temp/phase2-profile-final.log`.
Environment: macOS 27.0.1 arm64, Swift 6.4.2, Apple Container 1.7.1, Docker
29.9.3, Compose 5.7.0 and Node 26.2.0.

The guarded inventory was unchanged: one stopped BuildKit container, one
network, zero native volumes, and 30 SDK image reference/digest pairs. The CLI
list/inspect view hid current infrastructure and showed 28 images; the full
30-image SDK guard uses both `buildReference` and digest. This is evidence for
this run and inventory, not a promise about every machine or workload.

## Native bridge and guest verification, 2026-11-21

The stock profile passed all 15 native cases on 2026-11-21 with macOS 27.2.1
(26B131), Apple Container 1.7.1 and Compose 5.8.0. The SDK inventory
matched before and after: one stopped builder, one network, zero volumes, and
37 image reference/digest pairs. The local log is
`.build/temp/phase2-bridge-15.log`.

| Native case | Result | Time |
|---|---|---:|
| Compose service DNS | Pass | 63.99 s |
| Resolver-file recovery | Pass | 2.12 s |
| Compose Watch | Pass | 36.11 s |
| Published HTTP across network lifecycle | Pass | 8.01 s |
| Anchored default bridge with peer DNS and published HTTP | Pass | 7.40 s |

The anchor regression checked peer DNS before and after starting a workload on
the built-in bridge, then checked its published port after peer network teardown.
Run that case alone on an idle native runtime with the stock init image:

```sh
DOCKAIR_TEST_DEFAULT_ANCHOR=1 make test-native FILTER=nativeAnchoredDefaultNetworkPreservesDNSAndPublishedPort
```

Three additional tests exercised the DockAir Compose CLI through a private
gateway. Each checked its native inventory before and after.

| DockAir Compose workflow | Verified behavior | Time |
|---|---|---:|
| Service DNS | Health dependency, alias-based HTTP, stable IDs on repeated up, repeated down | 28.44 s |
| Multiple networks | One client reached two HTTP services by network-scoped aliases | 44.84 s |
| Named volume | Read-only reader saw shared data, a marker survived down/up, and down -v removed the volume | 49.83 s |

Run these inventory-checked cases one at a time using the commands in the
[Compose instructions](COMPOSE.md).

The final opt-in guest image delivered create, edit, rename, atomic save and
delete to a running workload's Linux inotify watcher in **21.1–26.3 ms** per
mutation. The initial sync and watch setup took 66.3 ms. The fixture checked the
file contents and the paired rename cookie. These timings are for one small
tree on this host. The source and repeatable test command are in the
[guest image instructions](../guest/README.md).

## 16 KiB init-disk read-ahead on the stock runtime, 2026-11-22

All **15 native Phase 2 cases** passed with the 16 KiB opt-in guest on
Apple's signed runtime and shipped kernel. Preflight and postflight
matched on one container, one network, zero volumes and 39 image
reference/digest pairs. The profile took 413 seconds.

| Candidate guest verification | Result | Time |
|---|---|---:|
| Compose service DNS | Pass | 63.20 s |
| Resolver-file recovery | Pass | 2.27 s |
| Nonroot Compose Watch, including sync, restart and gateway replacement | Pass | 35.11 s |
| Published HTTP across unrelated network teardown | Pass | 8.72 s |
| Anchored default bridge with peer DNS and published HTTP | Pass | 8.17 s |

The DNS client and server, Compose Watch app, published-port app and
anchored bridge app each logged `8192 -> 16 KiB verified` on their own
init disk. Their VM bundles identified the stock runtime handler, shipped
kernel and attached network. The native log and per-workload evidence
are in `.build/stock-readahead/parity/`.

The separate guest receiver test passed on the same candidate. Linux
inotify saw create, edit, rename, atomic save and delete in **22.8–26.6 ms**
per mutation after a 70.9 ms initial sync. Its evidence is in
`.build/stock-readahead/inotify/`. The regular opt-in guest now builds
with 16 KiB init-disk read-ahead. Its no-flag build reproduced the tested
archive byte for byte. DockAir still uses Apple's guest unless a caller
selects another image. [Memory and startup measurements](IDLE_MEMORY_FEASIBILITY.md#init-disk-read-ahead-on-the-shipped-apple-runtime) · [Guest settings and kernel-default build](../guest/README.md#init-disk-read-ahead)

On the stock runtime, a worker using the promoted guest reached
**256.47 MiB after 30 minutes idle**, 231.47 MiB above target. The same
worker then verified and released a second 96 MiB allocation with zero
workload OOM events or kills. [Warm footprint and recovery](IDLE_MEMORY.md#thirty-minute-hold-with-the-promoted-guest-on-stock-apple-container)

## Original roadmap completion criteria

The 15-case profile passed with the standard Docker Compose client on stock Apple Container 1.7.1. Separate tests cover the three additional deliverables in the original proposal.

- **Compose engine.** The Docker Compose plugin normalizes the project file. DockAir's engine provisions networks and volumes, starts services in dependency order and reconciles configuration changes. The four-service Nginx, Python, PostgreSQL and Redis example passed through recreation with its data intact. [DockAir Compose](COMPOSE.md#dockair-compose-cli) · [Four-service results](../examples/compose-opossum/README.md)
- **File events and hot reload.** With the opt-in guest mirror, a Linux inotify watcher observed create, edit, rename, atomic save and delete over vsock in 22.8–26.6 ms per mutation on this Mac, meeting the roadmap's sub-50 ms event target in that run. In separate end-to-end framework tests, the browser showed the new heading after a host save in 75.0 ms for Vite and 282.1 ms for Next.js. Nodemon served updated HTTP content in 1.210 s. [Guest mirror](../guest/README.md) · [Framework checks](../examples/vite-hmr/README.md#verify-automatically)
- **Memory and recovery.** The opt-in runtime demonstrated balloon control and another 96 MiB allocation after idle on a networkless worker. The promoted guest also completed the 30-minute hold and recovery on the stock runtime. The 25 MiB live-worker target is deferred research. Stock Apple Container remains the default. [Opt-in runtime results](IDLE_MEMORY.md#thirty-minute-hold-on-one-full-workload-worker) · [Stock-runtime hold and recovery](IDLE_MEMORY.md#thirty-minute-hold-with-the-promoted-guest-on-stock-apple-container)

<details>
<summary>Historical opt-in memory and recovery experiments</summary>

Apple Container 1.7.1's stock runtime owns the VM and exposes no balloon-control
operation to this gateway. The opt-in runtime's initial native probe measured a
**266.1 MiB** median VZ worker footprint across its last ten idle samples.
Repeating the original probe measured **196.96 MiB**. A diagnostic 16 KiB
kernel together with 16 KiB init-disk read-ahead and additional balloon
headroom measured **184.80 and 184.88 MiB** on two full-workload runs.
Both entered the recovery burst with at least 215 MiB in the balloon,
restored the 384 MiB VM allowance automatically and completed the 96 MiB
allocation with zero workload OOM events or kills. The 25 MiB target
remains open. With the ordinary opt-in controller and reduced read-ahead,
the two 150-second full-workload runs reached **168.00 and 184.72 MiB**.
The later same-worker trial recovered three consecutive 96 MiB bursts.
Its five-, five- and ten-minute warm medians were **184.75, 265.05 and
101.84 MiB**. The lowest ten-sample median with unchanged inflation was
**101.56 MiB**, 76.56 MiB above the 25 MiB goal.

The 30-minute follow-up used one fresh worker for two five-minute
conditioning cycles, the long hold and all three recoveries. Its cold
baseline was **84.86 MiB**. It measured **99.84 MiB at ten minutes** and
**100.22 MiB at thirty**. Its lowest ten-sample median at steady inflation
during the long hold was **99.63 MiB**. The final 96 MiB allocation passed
from **277 MiB of confirmed inflation**, with a full automatic restore and
zero workload OOM events or kills. The 25 MiB target remains open. Stock
Apple Container remains DockAir's default.
[Thirty-minute results](IDLE_MEMORY.md#thirty-minute-hold-on-one-full-workload-worker) · [Kiri engine and idle policy](KIRI_ENGINE.md) · [Runtime build and benchmark](../runtime/balloon/README.md)

The opt-in guest also accepts a slim `vmexec` built from Apple's pinned
sources. A matched 16 KiB startup comparison measured **14.27 → 10.31 MiB**
of helper file pages in the guest cache and **85.87 → 81.89 MiB** of host
worker footprint after starting the workload. In the 30-minute warm
comparison the slim worker ended at **222.24 MiB**, **197.24 MiB** above
target. It recovered another **96 MiB** from **271 MiB** of confirmed
inflation with zero workload OOM events or kills. The two workers began
the long hold 114.14 MiB apart. [Slim helper study](IDLE_MEMORY.md#slim-vmexec-in-the-opt-in-guest) · [Build instructions](../runtime/balloon/vmexec/README.md)

Four additional workers on this Mac alternated the helpers. The published
and slim 30-minute endpoints were **90.92 / 89.50 MiB** and **107.59 /
99.47 MiB**. The earlier 122.02 MiB gap did not repeat. Every final burst
verified a 96 MiB allocation after automatic recovery from inflation. The
four workers all met the proposed 95 MiB cold and 130 MiB warm
checkpoints. The 25 MiB live-worker target remains open.
[Alternating trials](IDLE_MEMORY.md#alternating-published-and-slim-vmexec-on-fresh-workers) · [Technical feasibility and decision criteria](IDLE_MEMORY_FEASIBILITY.md)

</details>

## Scope and related documents

`make test-phase2` measures the stock, single-gateway daily-development profile.
The DockAir Compose lifecycle, opt-in guest file mirror, and memory benchmark
have separate acceptance tests so their runtime and image requirements are explicit.

- [Compose](COMPOSE.md) and [compatibility](COMPATIBILITY.md)
- [Verification](VERIFICATION.md)
- [Compose Watch example](../examples/compose-watch/README.md)
- [Web app + PostgreSQL + Redis stack](../examples/compose-stack/README.md)
- [Original strategic roadmap](08_big_picture_and_strategic_roadmap.md)

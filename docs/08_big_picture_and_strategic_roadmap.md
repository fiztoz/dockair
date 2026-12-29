# 08. The Big Picture & Strategic Project Roadmap

This document outlines the macro vision, industry trajectory, and multi-phase strategic roadmap for the **Apple Container Foundation Platform** (`DockAir` / `apple-container-bridge`).

---

## 1. The Macro Paradigm Shift: Generations of Containerization

To understand where this project is heading, we must examine the generational evolution of local container runtimes on developer machines:

```
┌─────────────────────────────────────────────────────────────────────────────────────────────────┐
│                               GENERATIONS OF LOCAL CONTAINER RUNTIMES                           │
├─────────────────────────────────────────────────────────────────────────────────────────────────┤
│                                                                                                 │
│  [ GENERATION 1: 2013 - 2019 ]                                                                  │
│  - Architecture: Heavy monolithic VMs (VirtualBox, Boot2Docker, x86 QEMU).                      │
│  - Characteristics: Slow startup (45s+), painful file sync (NFS/vboxfs), high CPU drain.        │
│                                                                                                 │
│  [ GENERATION 2: 2020 - 2024 ]                                                                  │
│  - Architecture: Shared-VM Linux Engine (Docker Desktop, Colima, OrbStack).                     │
│  - Characteristics: Single shared Linux kernel for all containers. Fast, but persistent         │
│    background RAM/CPU waste (2–4 GB idle), and shared-kernel security vulnerability.            │
│                                                                                                 │
│  [ GENERATION 3: 2025 - 2027+ (THE CURRENT SHIFT) ]                                             │
│  - Architecture: MicroVM-as-a-Container & Hardware Sandboxing (Apple Container, Firecracker).  │
│  - Characteristics: Dedicated microVM per container, with a memory cost per running worker.     │
│    Hardware ARM EL2 security boundaries support isolated execution for AI agents.               │
│                                                                                                 │
└─────────────────────────────────────────────────────────────────────────────────────────────────┘
```

### Why Apple Built `apple/container` and `apple/containerization`
Apple's strategic intent is clear:
1. **Apple Silicon Hardware Synergy**: Maximize the unified memory architecture, asymmetric performance/efficiency cores, and hardware virtualization instructions (`ARM EL2`).
2. **Security & Sandboxing as a Core Value**: Move beyond Linux namespace isolation (which is vulnerable to kernel privilege escalations) to hardware hypervisor boundaries.
3. **The Rise of Local AI & Autonomous Agents**: As AI coding assistants (e.g., Antigravity, Claude Code, Cursor) dynamically execute untrusted code locally, macOS requires a fast, disposable sandbox that guarantees developer system safety.
4. **Server-Side Swift Expansion**: Provide a first-class local Linux compilation and testing environment for Swift cloud backends (Vapor, Hummingbird).

---

## 2. The Big Picture: The Unified Developer & AI Execution Engine

The ultimate goal of this foundation project is to create the **definitive developer platform for Apple Silicon** that bridges legacy Docker ecosystems with next-generation AI and cloud-native workflows.

```
+===================================================================================================+
|                                    THE UNIFIED FOUNDATION PLATFORM                                |
+===================================================================================================+
|                                                                                                   |
|    +--------------------------------+                  +--------------------------------+         |
|    |      DEVELOPER WORKLOADS       |                  |      AI AGENT & SECURE RUNS    |         |
|    |  - Docker CLI & Compose        |                  |  - Untrusted Python Code Exec  |         |
|    |  - Testcontainers Test Suites  |                  |  - LLM Autonomous Tools        |         |
|    |  - VS Code Dev Containers      |                  |  - Local ML / MLX Inference    |         |
|    |  - Web Backends & Databases    |                  |  - Clean-Room CI/CD Runners    |         |
|    +--------------------------------+                  +--------------------------------+         |
|                   │                                                     │                         |
|                   ▼                                                     ▼                         |
|  +---------------------------------------------------------------------------------------------+  |
|  |                             DOCKAIR UNIFIED CONTROL PLANE                                   |  |
|  |                                                                                             |  |
|  |  [ Docker REST API Gateway ]      [ vmnet DNS Service ]     [ On-Demand BuildKit Proxy ]    |  |
|  |  (/var/run/docker.sock)           (192.168.64.1:53)         (Multi-arch & cache mounts)     |  |
|  |                                                                                             |  |
|  |  [ FSEvents -> vsock Sync ]       [ Dynamic Memory Balancer][ Zero-Trust Ephemeral Sandbox] |  |
|  |  (Sub-50ms hot reload)            (Virtio Ballooning)       (Sub-300ms disposable microVMs) |  |
|  +---------------------------------------------------------------------------------------------+  |
|                                                  │ (Swift Framework / Mach IPC)                   |
|                                                  ▼                                                |
|  +---------------------------------------------------------------------------------------------+  |
|  |                          Apple Container & Virtualization Core                              |  |
|  |               (Virtualization.framework + vminitd + APFS Reflink + Rosetta 2)               |  |
|  +---------------------------------------------------------------------------------------------+  |
|                                                  │                                                |
|                                                  ▼                                                |
|  +---------------------------------------------------------------------------------------------+  |
|  |                            Apple Silicon Hardware (M1 / M2 / M3 / M4)                       |  |
|  +---------------------------------------------------------------------------------------------+  |
+===================================================================================================+
```

---

## 3. Strategic Project Roadmap (Phased Execution)

### December 2 developer readiness

**Estimated overall completion is 66%** `█████████████░░░░░░░`, weighting the five phases equally.
For Phases 1–3, all 13 of the 13 numbered roadmap deliverables have native acceptance evidence for
their stated scope. Phase 1 has 4 of 4, Phase 2 has 5 of 5 and Phase 3 has 4 of 4.
Broad custom Compose orchestration was completed on November 28, and full Dev Containers
compatibility completed on December 2. Every `devcontainer.json` property in the specification
passed natively or was refused with a reason. Of the 37 official ARM64 templates,
35 passed with unchanged project files. The two Conda/PostgreSQL templates
passed their own tests after a one-line volume change. Three amd64-only
templates remain outside this count. Phases 4 and 5 retain their earlier engineering estimates.
Stock Apple Container is the default. The 25 MiB target is deferred research.

DockAir Compose and Docker Compose produced the same 21 guest-written
records for service lifecycle hooks and one-off jobs. After a failed
drain, both clients kept the same service running and accepted a corrected
hook on the next `down`. Both also returned terminal control to the Mac
after an interactive hooked job. [Hook verification](VERIFICATION.md#compose-lifecycle-hooks-and-interactive-one-offs)

DockAir Compose now attaches to the original process of an interactive
service. Both clients reattached to replica 2 without sending input to
replica 1. A non-root service also gained and lost access to a group-owned
file across recreation, and resolved fresh names through two configured
nameservers. In VS Code, a Mac PostgreSQL client committed rows through
an unpublished sibling service before and after a gateway restart.
[Interactive services](VERIFICATION.md#compose-service-terminals-and-reattachment) · [Service settings](VERIFICATION.md#compose-service-hostname-group-access-and-dns) · [Database forwarding](VERIFICATION.md#vs-code-forwards-a-sibling-postgresql-service)

Docker Compose and DockAir Compose now run the upstream n8n PostgreSQL
project with its original service link and named volumes using n8n 2.47.4
from Docker Hub. With both clients, a published JavaScript workflow answered
fresh webhook requests before and after all three containers were recreated.
The owner session and encryption key survived. A separate stock test verified
that a link alias followed a replaced provider and stayed private to its
subscriber. [n8n and link verification](VERIFICATION.md#n8n-workflows-and-private-compose-links)

The official standalone TypeScript template passed strict compilation and
a Node test through the Dev Containers CLI with its original configuration.
With a 2 GiB editor guest, VS Code saved, compiled and executed two distinct
edits as the non-root `node` user. At 1 GiB the editor's compiler task
missed the 30-second deadline. [TypeScript CLI and VS Code results](VERIFICATION.md#official-standalone-typescript-dev-container)

On November 28, both Compose clients ran Plausible Analytics on stock Apple
Container with an ext4 ClickHouse log volume. The application accepted a
pageview, and its site and event survived a cold recreation of all three
services. DockAir Compose now applies the upstream open-file limits and
honors unset environment variables in the project's configuration.
[Plausible qualification](VERIFICATION.md#plausible-analytics-on-stock-apple-container)

The November 27 live rebuilds add native evidence within both open milestones.
A developer can now replace the app in the qualified shared-namespace project
through Docker Compose or VS Code while PostgreSQL keeps serving. The 11/13
count changes when an entire numbered deliverable meets its scope.
[Rebuild acceptance](VERIFICATION.md#rebuild-the-app-while-postgresql-keeps-serving)

The original Authentik 2026.8.5 release passed with both Docker Compose and
`dockair compose` on the opt-in ownership-aware guest, across two fresh
generations per client. All services became healthy, readiness returned HTTP
200, and a UID 1000, mode-0600 shared file survived recreation and a host
edit. Stock remains the default and reproduces the worker's ownership failure.
The opt-in guest also maintained consistent ownership pairs under concurrent
changes and peer reads. [Authentik and ownership evidence](VERIFICATION.md#authentik-and-linux-ownership-across-two-vms)

On stock Apple Container, the same VS Code editor resumed its real Docker
inspection across eight seconds of verified gateway socket absence. Custom
Compose dependency timeouts for `up`, `start` and `up --watch` were compared
with Docker Compose 5.8.0 on the same native IDs; eight targeted tests passed.
[Editor reconnect](VERIFICATION.md#vs-code-inspection-during-a-gateway-restart) ·
[Timeout verification](VERIFICATION.md#custom-compose-dependency-wait-timeout)

The unchanged lib/pq v1.12.3 checkout ran its PostgreSQL 18 Compose service and passed all
six Go test packages on this Mac. A query edit failed against the real database and restoring
the source passed on the same guest. The signed Compose CLI also imported and exported build
caches across independent workers. [Upstream project qualification](VERIFICATION.md#upstream-libpq-against-postgresql-18) · [Cache transfer](VERIFICATION.md#compose-cache-transfer-between-independent-workers)

Against Docker Compose 5.8.0's own fixtures, the stock custom orchestrator accepts
34 of 37 project models that Docker Compose itself can normalize. The two
latest additions request privileged builds and explicit BuildKit entitlements.
Developers can select the worker for both ordinary and linked builds. The
three remaining fixtures request a shared service network namespace,
`linux/386`, or the deliberately invalid `unsupported/unsupported` platform.
The shared-namespace fixture ran unchanged through both installed
`dockair compose up -d` and Docker Compose on a project-selected pod gateway.
VS Code also cold-opened the official PostgreSQL template through an installation
with the prebuilt pod bundle. [Installed workflow results](VERIFICATION.md#installed-compose-and-dev-containers-on-the-mac)

The stock builder also completed
the unchanged `linux/386` fixture through `dockair compose build`. Of 37
normalized fixtures, 34 pass stock custom `up` validation, one additional input
runs through custom `up` on the pod backend, and one additional input builds a verified 32-bit
artifact. The final input deliberately requests an invalid platform.
[Build evidence](VERIFICATION.md#cross-build-docker-composes-32-bit-alpine-fixture) ·
[Scope and reproduction](COMPOSE.md#coverage-of-upstream-compose-projects)

An unscoped `dockair compose build` built the official Python and PostgreSQL
Dev Container image from its unchanged Compose file. The opt-in pod ran
both services. Python 3.15.2 queried PostgreSQL 19.0 over loopback and the
row survived a new VM. A freshly imported ARM64 editor image can now start
directly from the local store on its first `pod up`. [Template qualification](VERIFICATION.md#building-the-official-python-and-postgresql-dev-container-image) · [First-start verification](VERIFICATION.md#first-pod-start-from-a-local-image)

On the stock runtime, a Dev Container can mount a read-only checkout and
give a tool write access to one explicitly selected file. The official
Docker-outside-of-Docker Feature also ran a sibling job through DockAir's
socket. The Linux Docker client launched and inspected the job, and both
the Mac and the workspace read its output. [Native checks](VERIFICATION.md#named-builders-and-dev-container-workspaces)

On the stock runtime, both the Dev Containers CLI and the installed VS Code
extension opened a workspace declaring one OCI Feature with two transitive
dependencies. The clients locked all three manifests. Two saved editor tasks
read the installer results in order as UID 1000.
[Feature dependency qualification](VERIFICATION.md#transitive-dev-container-features-from-an-oci-registry)

The opt-in `dockair compose pod` command now starts both members together.
Python queried PostgreSQL over shared loopback. After PostgreSQL crashed,
the database restarted on its original writable disk while the editor stayed
running. The database row also survived tearing down the VM and starting a
fresh one with the same named volume. Docker and Compose can discover the
running members. The Dev Containers CLI ran a workspace command, and the
installed VS Code extension saved the same open document before and after
the signed CLI upgraded PostgreSQL from 17.6 to 17.12. A failed provider
start restored the previous database and preserved the committed row.
Start the pair with `pod up --live-replacement` to enable this workflow.
The opt-in `pod up --project-networking` also ran Docker Compose 5.8.0's
unchanged four-service network fixture. Docker Compose found all four
services and both published ports. An HTTP request through the web service
returned a word from PostgreSQL via the Java API. The MariaDB service shared
PostgreSQL's loopback and could reach the API across their common network.
It could neither resolve nor connect directly to the web service on the
other network. Restarting the gateway preserved all six endpoint addresses
and both host ports. A separate cold run started and removed this same
stack through ordinary Docker Compose. For the PostgreSQL pair, Compose
also created both IDs before either process started, stopped and started
the services again, and retained committed data across a fresh VM.

The official PostgreSQL Dev Container template started from an empty project
through ordinary `devcontainer up`. The `vscode` user saved a host-visible
edit and queried PostgreSQL over loopback. From a fresh local checkout,
VS Code 1.148.0 and Dev Containers 0.469.0 built the same template and
saved two edits as UID 1000. PostgreSQL accepted the loopback query and
the external editor cache survived `down -v`. In a running project, ordinary
Docker Compose replaced the app twice and VS Code rebuilt the official
template's app after a Dockerfile edit. PostgreSQL kept its container,
VM and start time in both workflows. In a later VS Code rebuild, the developer
added a fresh host directory to the app. The non-root editor read the new
share while PostgreSQL kept serving its committed row.
[Editor mount verification](VERIFICATION.md#adding-a-host-directory-during-vs-code-rebuild)

An installed gateway also added, replaced and
removed a new service in the running database namespace while the original
app kept the same PostgreSQL session. A separate run added an independent VM
to the running project. Its HTTP service was reachable from the Mac and by
DNS alias from the existing app. A fresh VM recovered its dedicated volume
after removal, and the original SQL connection stayed open. Both the DockAir
CLI and Docker Compose also moved an independent worker onto another project
network and back while the database served the same connection. The Dev
Containers CLI opened and saved a workspace using a delegated directory
bind on the opt-in gateway. In a four-service project, Docker Compose and
DockAir's Compose client each moved PostgreSQL and its namespace-sharing
app to another network and back. Both
services retained their named volumes, and an unrelated TCP connection stayed
open across both moves. A targeted database update with an unselected running
app returned a conflict and left the original pair serving.
The official Go and PostgreSQL Dev Container also passed in the CLI and VS Code.
Go compiled as UID 1000, PostgreSQL reported healthy, and the app reached the
database using the template's `localhost` setting.
[Go and PostgreSQL qualification](VERIFICATION.md#official-go-and-postgresql-dev-container)

A 32-bit x86 image is refused with Rosetta's reason, because Rosetta runs 64-bit x86 programs only.
The [official template sweep](DEVCONTAINERS.md#official-templates) and [Conda follow-up](VERIFICATION.md#conda-follow-up-on-december-2) completed the Phase 3 Dev Containers milestone. The ARM64 results include 35 unchanged templates and two working projects with a corrected PostgreSQL volume target.
[Shared namespace network changes](VERIFICATION.md#moving-postgresql-with-a-shared-network-namespace) ·
[Network change verification](VERIFICATION.md#moving-a-worker-between-project-networks) ·
[Delegated workspace](VERIFICATION.md#delegated-workspace-binds-in-a-compose-dev-container) ·
[Live rebuild results](VERIFICATION.md#rebuild-the-app-while-postgresql-keeps-serving) ·
[Cold client results](VERIFICATION.md#cold-starts-through-docker-compose-and-dev-containers) · [Four-service explicit pod results](VERIFICATION.md#four-service-compose-project-networking) ·
[Native network result](NETWORK_BRIDGE_COLLISION.md#standalone-linuxpod-on-a-stock-managed-network)
[Native lifecycle check](VERIFICATION.md#postgresql-restart-in-a-running-compose-pod) · [VS Code attachment](VERIFICATION.md#attach-vs-code-to-a-running-compose-pod)

Teams can use the stock runtime today for the verified Compose, Testcontainers,
Buildx and VS Code workflows. Two project requirements affect that decision.
An independent Apple Container client can still collide with a DockAir bridge.
A host-mounted checkout can briefly return a stale name after a Mac editor's
atomic save. Projects that need immediate Linux filesystem consistency can
keep the checkout on a Linux volume and edit it from the Dev Container.
[Bridge reproduction](NETWORK_BRIDGE_COLLISION.md) · [Workspace behavior](DEVCONTAINERS.md#workspace-consistency-on-stock-apple-container) · [Linux-volume checkout](DEVCONTAINERS.md#keep-the-git-checkout-on-a-linux-volume)

Developers can now run migrations and test jobs with `dockair compose run --rm`.
The signed CLI matched Docker Compose on piped input, exit status, shared SQL
data, optional service ports and cleanup while a regular service kept running.
[One-off job verification](VERIFICATION.md#one-off-compose-jobs-on-stock-apple-container)

DockAir Compose also preserved a running service through repeated provenance-only
rebuilds and replaced it after a source edit changed its image. The signed CLI
and Docker Compose 5.8 applied service capability limits to the actual Linux
process. [Rebuild results](VERIFICATION.md#compose-rebuilds-with-updated-provenance) · [Linux capability results](VERIFICATION.md#linux-capabilities-in-a-compose-service)

VS Code's installed Dev Containers extension rebuilt both a Dockerfile workspace
and the app in a Compose workspace. The editor preserved the developer's edit
and saved a second change from the new guest. In Compose, PostgreSQL kept the
same running guest, data volume and committed row.
DockAir Compose also ran the labeled Python, PostgreSQL and Redis checkout.
The Docker CLI found the three services, their bridge and their data volumes
by owner label. [Compose editor rebuild](VERIFICATION.md#vs-code-rebuild-of-a-compose-workspace) · [Dockerfile editor rebuild](VERIFICATION.md#vs-code-rebuild-container-on-stock-apple-container) · [Compose label checks](VERIFICATION.md#compose-resource-labels-in-the-python-postgresql-and-redis-checkout)

The standard Compose 5.8 client now obtains the daemon clock it needs to
start its event monitor. It rebuilt the Python app through Watch while
PostgreSQL and Redis retained their data. DockAir's own Compose CLI also
started an app through an optional backend failure and blocked an app whose
required migration failed. DockAir now follows `depends_on.restart: true`
during a provider update, explicit restart or project-wide Watch rebuild.
The opted-in app kept its container ID and rebooted once. A scoped Watch
on the provider preserved the app's running guest. Five additional checks
matched Docker Compose on fast-exiting prerequisites and replicated
migrations. The app ran after exit 0 and stayed unstarted after exit 19.
[Docker Compose Watch](VERIFICATION.md#docker-compose-58-event-subscription) · [Optional dependencies](VERIFICATION.md#optional-compose-dependencies-on-stock-apple-container) · [Restart results](VERIFICATION.md#dependency-restarts-on-stock-apple-container) · [Startup and migration results](VERIFICATION.md#startup-order-and-replicated-migrations)

The signed DockAir CLI can scale a running service, target a replica with
`exec --index` and deliver Watch edits across replicas. A web service
scaled from one guest to three on stock Apple Container while preserving
the original guest's identity and port. Its client resolved the current
replica addresses after each configuration change.
[Replica verification](VERIFICATION.md#compose-replicas-on-stock-apple-container)

DockAir Compose now detects named volumes shared by concurrent services. A
Redis backup sidecar mounted a snapshot read-only while the writer kept
running. Developers can resume existing containers with `dockair compose start --wait`
after editing a Compose file. A multi-network service can also select its
guest default gateway with `gw_priority` independently of its primary
network and fixed MAC addresses. DockAir and Docker Compose matched in
four native network-priority checks. [Compose routing results](VERIFICATION.md#compose-network-priority-on-stock-apple-container)
A non-root Dev Container can now
use numeric `--group-add` values for group-owned tools and files.
[Native developer workflow results](VERIFICATION.md#shared-compose-volumes-service-startup-routing-and-dev-container-groups)

The November 22 release checks added three developer workflows. DockAir
Compose can recreate a service with an explicit container name and update
DNS for its peer. The default managed Docker builder reused a cache mount
across multi-stage builds. VS Code installed and activated Prettier in a
stock Linux Dev Container and formatted files across a gateway restart.
[Compose verification](PHASE2.md#current-phase-2-priorities) · [Managed cache](BUILDKIT.md#docker-driver-build-and-load-through-one-socket) · [VS Code formatter](DEVCONTAINERS.md#format-javascript-with-a-remote-workspace-extension)

PostgreSQL also started with a Compose file secret. Build-only grants
passed a required BuildKit step and an exported-layer check. The existing
managed builder executed Dockerfile steps for both arm64 and amd64, then
loaded one tag that ran locally on both platforms. A Linux-volume Dev
Container checkout preserved uncommitted Git changes across recreation
and saw an atomic rename on its first guest read.
[Native results](VERIFICATION.md#compose-file-grants-and-native-two-platform-builds) · [Linux-volume checkout](DEVCONTAINERS.md#keep-the-git-checkout-on-a-linux-volume)

Developers can also run a shell or pipe a command into a running service
with `dockair compose exec`. With the Mac system socket absent, Java, Go
and Node automatically found DockAir's per-user socket in fresh profiles.
Python selected the absent system socket in its pristine profile, then
passed through a saved Docker CLI context pointing at the per-user alias.
All four executed guest workloads with default Ryuk and restored the native
inventory. All four also discovered the administrator-installed
`/var/run/docker.sock` in fresh profiles, ran their workloads with Ryuk and
restored the gateway inventory between clients. [Compose results](VERIFICATION.md#compose-exec-and-testcontainers-endpoint-discovery) · [Client discovery and cleanup](TESTCONTAINERS.md#verify-how-the-four-clients-find-dockair)

| Phase | Estimate | Verified scope and remaining work |
|---|---:|---|
| 1 · Compatibility | 100% | The Docker CLI reached the documented API 1.45 lifecycle routes over the per-user and system socket aliases. Native checks covered Apple RPC-backed container operations, independent stdout and stderr, and interactive terminals. Private Docker Hub, GHCR and ECR all passed login, push, digest-pinned pull and logout with macOS Keychain. The compatibility contract lists supported API operations. [Compatibility contract](COMPATIBILITY.md) · [Socket and client results](VERIFICATION.md#opossum-host-dns-and-testcontainers-system-socket-on-november-22) · [Docker Hub](VERIFICATION.md#live-private-docker-hub-push-and-pulls) · [GHCR and ECR](VERIFICATION.md#private-ghcr-and-ecr-with-macos-keychain) |
| 2 · Developer experience | 100% | Broad DockAir Compose orchestration completed on November 28: all 94 Compose service fields are handled, 23 of 39 `awesome-compose` projects plus upstream self-hosting stacks passed, and all 15 Phase 2 profile cases passed. A Node checkout preserved its dependency volume across recreation. `dockair compose stop reader` and `up` preserved the service files while its dependency kept running. A separate project used another owner's bridge and volume, then removed its services while preserving the shared resources. Stock DNS, Watch and published ports have native coverage. With a temporary split resolver, ordinary macOS `curl` reached both generations of an unpublished service by name. The Mac dropped the name after teardown. Two independent DockAir gateways now share the built-in bridge safely through an owner restart and opt-out. Direct Apple clients can still trigger the native fault. [Compose results](COMPOSE.md#dockair-compose-on-upstream-projects-2026-11-28) · [Checkout results](VERIFICATION.md#developer-checkout-checks-on-stock-apple-container) · [Host DNS](SERVICE_DNS.md#resolve-a-service-from-the-mac) · [Bridge scope](NETWORK_BRIDGE_COLLISION.md) |
| 3 · Build and testing | 100% | Completed on December 2: every `devcontainer.json` property has native coverage, and 35 of 37 ARM64 templates passed with unchanged project files. Both Conda/PostgreSQL projects passed their upstream tests after a one-line volume change. [Property support](DEVCONTAINERS.md#devcontainerjson-property-support) · [Official templates](DEVCONTAINERS.md#official-templates) JUnit and Node ran with default Testcontainers cleanup. The Go and Python example suites, Buildx registry caches, local Dev Container Feature ordering and VS Code debugger recovery have native coverage. An editor-forwarded HTTP port served fresh responses after the gateway restarted. Docker SDK registry inspection followed a changed private tag and retained a digest pin over HTTPS. Strict workspace consistency remains unsupported on stock VirtioFS. The managed builder executed Dockerfile steps and ran the loaded image on both arm64 and amd64. The signed `dockair buildkit --worker` CLI served a Rosetta worker that executed both arm64 and amd64 Dockerfile steps. The managed Docker driver built from a private base and verified SSH agent forwarding with a signed challenge. [BuildKit boundaries](BUILDKIT.md) · [Workspace results](DEVCONTAINERS.md#workspace-consistency-on-stock-apple-container) · [Testcontainers](TESTCONTAINERS.md) |
| 4 · AI sandbox | 30% | Meet the end-to-end latency target and implement the host Metal/MLX sidecar. |
| 5 · Kubernetes and cloud | Local Kubernetes verified; cloud and desktop validation in progress | [Lifecycle, forwarding, images, storage and recovery](KUBERNETES.md) work on owned clusters. 0.25.0 adds [diagnostics and explicit repair](KUBERNETES.md#check-cluster-health) and preserves known exit codes for [offline isolated jobs](KUBERNETES.md#run-an-offline-job-in-a-separate-vm). 0.26.0 adds offline VM access, named disks and [local LoadBalancer access](KUBERNETES.md#open-a-local-loadbalancer). Next: [Linux KVM guest boot](CLOUD.md#opt-in-kvm-verification) and [Orchard navigation](DESKTOP.md#view-in-orchard). |

DockAir's four-service Opossum example passed two generations on the stock
runtime. PostgreSQL and Redis retained their records. Upstream Opossum 1.1.0
also passed on the anchored default bridge. The Mac reached the stack by its
project-qualified DNS name and through its published port.
[Opossum host DNS results](VERIFICATION.md#opossum-host-dns-and-testcontainers-system-socket-on-november-22)

In a separate VS Code session, the editor staged an edit, recovered the index after a
gateway restart, then unstaged the file while preserving its contents.
[Four-service verification](VERIFICATION.md#four-service-compose-testcontainers-discovery-and-vs-code-source-control) · [Editor verification](DEVCONTAINERS.md#stage-and-unstage-a-saved-file-in-source-control)

```
2026 Q3               2026 Q4               2027 Q1               2027 Q2+
  │                     │                     │                     │
  ├─► [ PHASE 1 ] ──────┼─► [ PHASE 2 ] ──────┼─► [ PHASE 3 ] ──────┴─► [ PHASE 4 & 5 ]
  │   Compatibility     │   Developer UX &    │   Advanced Build    │   AI Sandboxing, K8s
  │   Foundation Core   │   Compose Parity    │   & Testing Suites  │   & Cloud Parity
```

---

### Phase 1: Compatibility Foundation Core (Milestone 1)
* **Goal**: Establish the base daemon and Unix socket interface so the standard `docker` CLI operates seamlessly.
* **Deliverables**:
  1. **Docker REST API Unix Socket Daemon**: Listens on `/var/run/docker.sock` and `~/.docker/run/docker.sock`, implementing Docker API v1.45 routes (`_ping`, `version`, `containers/*`, `images/*`).
  2. **Mach IPC Translation Layer**: Direct translation of Docker container lifecycle commands to `apple/container` and `apple/containerization`.
  3. **Binary Stream Multiplexer**: Implements the 8-byte Docker stream framing for `docker logs`, `docker exec`, and interactive TTYs.
  4. **macOS Keychain Credential Sync**: Transparent registry authentication for Docker Hub, GitHub Packages, and AWS ECR.

---

### Phase 2: Developer Experience & Multi-Container Compose Parity (Milestone 2)

**November 28 completion.** The DockAir Compose engine deliverable met its agreed bar. Every one of the 94 Compose service fields is applied, accepted only for values DockAir already honors, or refused with its reason before any resource exists. `dockair compose up` passed 23 of the 39 awesome-compose projects and the self-hosting stacks; every other failure is sample rot or a documented limit. `make check` passed, and the Phase 2 profile passed all 15 cases. [Field support](COMPOSE.md#service-field-support) · [Upstream projects](COMPOSE.md#dockair-compose-on-upstream-projects-2026-11-28)

The stock runtime passed all 15 cases in the [single-gateway profile](PHASE2.md), including DNS, published ports and Compose Watch. DockAir anchors its bridges against the observed native network fault. Independent native clients remain exposed. The CLI also has a [DockAir Compose engine](COMPOSE.md) and an opt-in [guest file mirror](../guest/README.md).

**November 22 decision.** The Phase 2 memory investigation is complete for the current stack. The opt-in guest reduced cold footprint and passed recovery. Phase 2 can ship independently of the 25 MiB research goal. Revisit the footprint if a new reclamation mechanism becomes available or a workload shows a memory regression. Stock Apple Container remains the default. [Measured memory and startup trade-off](IDLE_MEMORY_FEASIBILITY.md#init-disk-read-ahead-on-the-shipped-apple-runtime) · [Warm recovery evidence](IDLE_MEMORY.md#thirty-minute-hold-with-the-promoted-guest-on-stock-apple-container)
* **Goal**: Enable seamless execution of multi-container microservice stacks and eliminate file-watching and volume-locking friction.
* **Deliverables**:
  1. **Native macOS `/etc/resolver` & `vmnet` DNS Integration**: Leverages `container system dns create` and local resolver daemons to map container names (`web`, `api`, `database`) dynamically to microVM IPs.
  2. **`docker compose` Orchestration Engine & Opossum Synergy**: Fully parses standard `compose.yaml` files, provisions shared `vmnet` bridge networks on macOS 26 Tahoe, and manages service startup dependency DAGs.
  3. **Volume Brokering Subsystem**: Automatically routes named volumes to host APFS directory shares mounted via `virtiofs`, eliminating single-writer block device locks across multi-container services.
  4. **`FSEvents` $\rightarrow$ `inotify` vsock File Synchronizer**: Low-latency file event bridge pushing macOS file modifications over vsock port 4040 to trigger instant hot-reloading in Vite, Next.js, and Nodemon.
  5. **Memory use and recovery**: Record the cold and warm worker footprint and verify that the running workload can allocate memory again after idle. The opt-in runtime demonstrates balloon control on networkless workers. The 25 MiB figure is a longer-term research goal.

---

### Phase 3: Advanced Build & Automated Testing Certification (Milestone 3)

**December 2 completion.** Deliverable 4 met its bar, completing all four Phase 3 deliverables. Every `devcontainer.json` property in the specification's schema works through DockAir or is refused with its reason, and one native verifier covers them. The 40 official templates ran the way upstream CI tests them. Of the 37 with ARM64 images, 28 passed unchanged on a stock gateway and seven passed unchanged on a pod gateway. Two additional pod projects passed with the PostgreSQL volume correction. The sweep found and fixed these DockAir gaps:
- seccomp and AppArmor `unconfined` options;
- long volume names;
- Docker in Docker;
- Apple's 1 GiB default for Dev Containers;
- BuildKit HTTP/2 control-frame (`25d230c`) and stream-reset (`dbadee9`) rate limits;
- stalled image pulls;
- >2 GiB OCI layer extraction writes (`61f80bf`);
- nested mounts in Engine-managed pods (`5aa22e1`).

`anaconda` passed unchanged with its digest-verified Microsoft base preloaded. Both Conda/PostgreSQL templates passed after mounting their fresh named volume at `/var/lib/postgresql`. Their original tests queried PostgreSQL and generated a plot. `powershell`, `universal` and `dotnet-mssql` have no arm64 images. [Property support](DEVCONTAINERS.md#devcontainerjson-property-support) · [Official templates](DEVCONTAINERS.md#official-templates)

* **Goal**: Provide 100% parity for complex Docker builds and automated integration test suites.
* **Deliverables**:
  1. **Managed BuildKit Integration (`apple/container-builder-shim`)**: Connects to the official `container builder` microVM daemon, delivering multi-stage cache mounts (`--mount=type=cache`), secret injection, and fast local exports.
  2. **Rosetta 2 Multi-Platform Builds**: Seamlessly compile and output `linux/amd64` and `linux/arm64` images on Apple Silicon.
  3. **Testcontainers Certification**: Verify zero-configuration compatibility with Java (JUnit), Go, Python, and Node Testcontainers test suites.
  4. **VS Code Dev Containers Extension**: Full compatibility with `.devcontainer/devcontainer.json` configurations.

---

### Phase 4: Next-Gen AI Agent & Sandboxing Engine (Milestone 4)

**Release decision:** Phase 4 AI work is deferred until after the first public release.

* **Goal**: Provide the ultimate secure, hardware-accelerated runtime for AI agents and LLM code interpreters.
* **Deliverables**:
  1. **Sub-200ms Ephemeral Sandbox API**: Specialized Swift and REST API for AI agents to spawn an untrusted code sandbox, execute Python/Bash scripts, capture output, and terminate in under 300ms total.
  2. **Zero-Network Hardened Profile**: Hardware-isolated execution environment with no network access, read-only host mounts, and strict memory limits.
  3. **Host Metal / MLX AI Sidecar Proxy**: Bridges sandboxed agent microVMs over `virtio-vsock` to host-native MLX / Metal inference engines, delivering 100% Apple Silicon GPU speed while maintaining hardware isolation.

---

### Phase 5: Kubernetes & Cloud Parity (Milestone 5)
* **Goal**: Extend the runtime to Kubernetes and hybrid server deployments.
* **Deliverables**:
  1. **Local Kubernetes and runtime isolation**: [Phases 5.1–5.5](KUBERNETES.md) cover feasibility, cluster ownership and private kubeconfigs, Service forwarding, local images and restart. Static and opt-in dynamic storage, a Helm reader, HTTP Ingress, a dedicated worker and two-node recovery have [native verification](VERIFICATION.md). Ordinary Pods still share their node VM. In 0.24.0, `isolated-run` pairs one explicitly submitted, scheduling-gated Pod with a separate offline Apple VM. It is not a CRI handler. Research remains for scheduling, CNI, volumes, logs and exec; the tested stock worker lacked KVM.
     - **0.25.0 reliability:** The gateway checks runtime readiness, can wait in the foreground, recovers eligible interrupted workloads and reports guest memory and disk use. Cluster diagnostics are read-only unless `--repair` is selected. Recovery preserves saved isolated-job results.
     - **0.26.0 Kubernetes parity:** Verified isolated-job logs, attached exec, loopback forwarding, named Apple disks and [two-node interruption recovery](VERIFICATION.md#isolated-jobs-across-a-two-node-outage-0260). Local LoadBalancer access uses existing NodePorts. Scheduling research confirmed that a RuntimeClass alone cannot provide VM isolation. Future declarative work must retain explicit local authorization; CRI, CSI and external IP management remain separate.
  2. **Linux Cloud Hypervisor**: The [source-built client](CLOUD.md) manages a local VMM through its private Unix socket. ARM64 Linux builds and socket tests passed. Verify a real guest on a KVM-capable Linux host before claiming server parity.
  3. **Orchard native GUI integration**: [DockAir Desktop](DESKTOP.md) provides CPU and memory charts, log inspection, confirmed start/stop and a container link to Orchard. A private gateway verified controls and link resolution across a rename. Opening the matching resource in Orchard still needs an installed-app test.

---

## 4. Value Proposition & Strategic Advantages

| Strategic Pillar | Legacy Docker Desktop | Colima | Apple Container Foundation (`DockAir`) |
| :--- | :--- | :--- | :--- |
| **Licensing** | Commercial / Paid Tier | Open Source (MIT) | **100% Open Source (Apache 2.0)** |
| **Battery Life & Idle RAM** | High Drain (2–4 GB idle) | Moderate Drain (1.5–3 GB idle) | 256.47 MiB warm for one tested live worker with the opt-in guest and stock runtime. [Measurement](IDLE_MEMORY.md#thirty-minute-hold-with-the-promoted-guest-on-stock-apple-container) |
| **Security Isolation** | Shared Linux Kernel | Shared Linux Kernel | **Hardware ARM EL2 MicroVMs** |
| **Startup Speed** | 15 – 30 seconds | 8 – 15 seconds | **~400 – 800 ms (Sub-second)** |
| **AI Agent Sandboxing** | Risky (Kernel shared) | Risky (Kernel shared) | **Hardware-Hardened Sandbox** |
| **macOS Native Integration**| Electron / Go | Bash / Lima | **Pure Swift, XPC, Keychain, APFS** |

---

## 5. Potential Risks, Challenges & Mitigations

1. **Risk: macOS Internal Framework Changes**:
   * *Mitigation*: Build against public `Virtualization.framework` and official open-source `apple/containerization` protocols rather than private APIs.
2. **Risk: High Memory Pressure with 30+ MicroVMs**:
   * *Mitigation*: Aggressive virtio memory ballooning + on-demand microVM sleep when containers receive no traffic for 5+ minutes.
3. **Risk: Docker API Spec Drift**:
   * *Mitigation*: Maintain compatibility with the standard Moby Engine v1.45+ specification and run automated compliance test suites.

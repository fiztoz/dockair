# DockAir

A working Docker Engine API gateway for **Apple Container 1.8.x** on Apple Silicon. DockAir exposes a private Unix socket, translates supported Docker operations through Apple’s public Swift/XPC clients, and brokers named volumes as shared host directories.

DockAir is an independent project. It is not affiliated with Apple or Docker, and it is not a complete Docker Engine. The [compatibility contract](docs/COMPATIBILITY.md) is the support boundary. See [Contributing](CONTRIBUTING.md), [Security](SECURITY.md) and the [Apache License 2.0](LICENSE).

This repository started as [research](docs/README.md). DockAir 0.27.0 requires **Apple Container 1.8.x** (Swift packages pinned to apple/container 1.8.0 and apple/containerization 0.60.1). For **1.7.x**, use the [DockAir 0.21.0 release](https://github.com/fiztoz/dockair/releases/tag/v0.21.0).

**0.27.0 candidate (unreleased):** The [unified Mac installer](docs/INSTALLATION.md#unified-mac-installer-unreleased) includes [DockAir Desktop](docs/DESKTOP.md) and the CLI. LinuxPod helpers are optional. The gateway now uses familiar Docker Hub image names and reports container uptime and observed exit codes. Restart the updated gateway before using Desktop to inspect Docker Hub images. The published v0.26.0 package remains CLI-only.

**New in 0.26.0:** [Open a local LoadBalancer](docs/KUBERNETES.md#open-a-local-loadbalancer) on loopback. The Service keeps its existing NodePorts and status. The image-pull watchdog now checks for a stall and claims the timeout under one lock.

**Since 0.25.0:** `dockair start` checks runtime readiness. Use `dockair serve --wait-for-runtime` for foreground startup during an interrupted connection, `dockair resources` for guest memory and bundle sizes, and `dockair k8s doctor NAME` for read-only diagnostics. Add `--repair` only to request cluster start recovery.

**New in 0.26.0:** [Keep data across isolated job VMs](docs/KUBERNETES.md#keep-data-across-isolated-jobs) with an explicitly created 1 GiB Apple disk. Pass `--volume NAME` to mount it at `/data`. This is local storage, not a Kubernetes PVC.

**New in 0.26.0:** [Forward one guest TCP port](docs/KUBERNETES.md#forward-a-port-to-an-isolated-job) with `dockair k8s isolated-forward lab web :8080`. The VM stays offline. Other local processes can connect while the forward runs.

**New in 0.26.0:** [Run a command inside an active isolated job VM](docs/KUBERNETES.md#run-a-command-inside-a-running-job) with `dockair k8s isolated-exec lab ticker /bin/hostname`. Use `-i` for stdin, without a TTY.

**New in 0.26.0:** Read a running [isolated job’s combined output](docs/KUBERNETES.md#read-a-running-jobs-output) with `dockair k8s isolated-logs lab probe --tail 20 -f`. No output is retained by DockAir after cleanup.

**Since 0.24.0:** Run a [foreground Kubernetes job in its own offline Apple VM](docs/KUBERNETES.md#run-an-offline-job-in-a-separate-vm). The release CLI includes `isolated-run` and `isolated-clean`. Normal Pods still share their node VM.

**Since 0.23.0:** Add a [dedicated Kubernetes worker](docs/KUBERNETES.md#add-a-dedicated-worker) with `dockair k8s create --name dev --workers 1`. `dockair k8s start dev` can recover the worker alone or both stopped VMs. `create`, `load` and `start` now flush node files before reporting success. Clusters still default to one node with no optional add-ons.

0.22.1 added reconnection after Apple’s API service returns and recovery of eligible workloads when Apple loses their start times. 0.22.0 introduced `dockair k8s` for local Kubernetes clusters, resolved reused image names exactly, and added support for saving images that were pulled for one platform. Since 0.20.0 DockAir adds `docker system df`, `docker image save` and `history`, container sizes, and every Docker Engine 26.1 `docker ps` filter with recency and limits. DockAir 0.20.0 remains the Apple Container 1.6.x release, and 0.19.0 the 1.3.x release. Compose container recreation and Docker-driver builds from local native images, including the Dev Containers CLI UID-derived image workflow, remain available. Native Dev Containers checks cover 35 unchanged ARM64 templates and two Conda/PostgreSQL projects with a corrected data-volume mount. Journaled Linux ext4 volumes let PostgreSQL/Redis Testcontainers modules use their default data paths. Buildx's Docker driver, Ryuk cleanup, automatic ports, multiple networks with scoped DNS, supervision and terminal recovery remain available. The roadmap still has open goals for full Docker/Compose/Buildx compatibility and the GPU proxy. The [compatibility contract](docs/COMPATIBILITY.md) is the source of truth for shipped behavior.

## Phase 2: single-gateway developer baseline

`make test-phase2` verifies the [named day-to-day workflows](docs/PHASE2.md): Compose health/DNS/multiple networks, non-root Compose Watch and guest notifications, recovery, persistent ext4 data, archive ownership, and a web app + PostgreSQL + Redis stack. The cached-image-only profile runs 15 native cases sequentially and checks the complete SDK resource inventory before and after, including infrastructure images hidden by Apple's CLI.

DockAir defaults to stock Apple Container. The Compose command builds and runs supported projects, and `dockair compose watch` applies the project's `develop.watch` rules as you edit. The example app runs as an ordinary Linux user and receives file changes through inotify. A separate opt-in guest offers a low-latency file mirror for Vite, Next.js and Nodemon. [Compose Watch example](examples/compose-watch/README.md) · [Opt-in guest](guest/README.md) · [Phase 2 evidence](docs/PHASE2.md)

**Native networking:** On macOS 27.3 and later, the CLI relies on the macOS bridge fix and skips the idle 200 MiB default-network VM. Earlier systems keep the anchor and conservative start checks. Set `DOCKAIR_DEFAULT_NETWORK_ANCHOR=1` to force the workaround or `0` to disable the anchor. Managed networks still use their DNS helpers. See [bridge reuse and recovery](docs/NETWORK_BRIDGE_COLLISION.md).

## Local Kubernetes

`dockair k8s create --name dev` starts a single-node Apple Kubernetes cluster with a private kubeconfig, and `--workers 1` adds a dedicated worker VM; `dockair k8s list`, `status`, `kubeconfig` and `delete` manage it, and `dockair k8s start dev` recovers a stopped cluster or just its worker. `dockair k8s load dev myapp:dev` copies a local image into the cluster, so pods run it without a registry, and `dockair k8s forward dev web 8080:80` opens a Service at `http://127.0.0.1:8080`. Clusters created this way belong to one DockAir data directory and are deleted only after an ownership check. See [Local Kubernetes](docs/KUBERNETES.md) for the verifier that runs a DockAir-built image without a registry, [static](docs/KUBERNETES.md#keep-data-across-pod-replacement-and-node-restarts) or [dynamically provisioned](docs/KUBERNETES.md#provision-a-volume-on-demand) node-local volumes, a [Helm chart](docs/KUBERNETES.md#use-helm-with-a-private-kubeconfig) that serves the same data after both VMs restart, and [local HTTP Ingress](docs/KUBERNETES.md#route-local-http-with-ingress).

## Phase 5 experiments

- [One offline job per Apple VM](docs/KUBERNETES.md#run-an-offline-job-in-a-separate-vm): submit a foreground job explicitly. Normal Kubernetes Pods still share a node VM.
- [Linux Cloud Hypervisor client](docs/CLOUD.md): build `dockair-cloud` to manage one VM over a private local socket.
- [DockAir Desktop and Orchard](docs/DESKTOP.md): monitor CPU, memory and logs, confirm start/stop, or open the selected native container in Orchard.

The published v0.26.0 downloads do not include Desktop or the Linux client. This checkout’s [unified Mac installer](docs/INSTALLATION.md#unified-mac-installer-unreleased) packages Desktop and the CLI with optional LinuxPod helpers. The Linux client remains separate. The [native desktop](docs/DESKTOP.md) includes a menu bar, searchable overview, [Compose projects](docs/DESKTOP.md#compose-projects-unreleased), a [Kubernetes dashboard](docs/DESKTOP.md#kubernetes-unreleased), live logs, an interactive guest shell and confirmed container, image, volume and network actions.

## Install for everyday use

For a working app, open the [Python and PostgreSQL example](examples/compose-development/README.md#open-in-vs-code)
in VS Code with Dev Containers, or start the [Dockerfile checkout](docs/COMPOSE.md#build-from-a-checkout)
with `dockair compose up -d --wait`.
Rerun the same command after editing a service's environment or image. DockAir replaces the changed
service and keeps unchanged siblings running. [Apply a Compose configuration change](docs/COMPOSE.md#apply-a-service-configuration-change)

For a local database password, grant the database service a read-only file.
For a private package install, pass the file to the Dockerfile through
`build.secrets`. [PostgreSQL password-file example](docs/COMPOSE.md#mount-a-local-config-or-secret-file) · [BuildKit secret example](docs/COMPOSE.md#use-a-file-only-during-a-build)

From this checkout, run `./install.sh` to check prerequisites and install `dockair` at `~/.local/bin/dockair`. In a terminal it offers native macOS Yes/No dialogs (terminal fallback) for prerequisite remedies, PATH setup, starting services and selecting a Docker context. Each optional action defaults to **No** and needs separate approval. Use `--interactive` to explicitly request dialogs, `--terminal` for terminal prompts, `--check` for read-only readiness, or `--non-interactive` for installation without optional changes. It supports safe upgrades, `--binary PATH` for a prebuilt executable without Xcode, `--prefix PATH`, and `--uninstall` without deleting runtime data. It never invokes `sudo` or silently changes your Docker setup.

To opt in to the bundled LinuxPod backend, run `make pod-bundle` and then `./install.sh --with-pod --non-interactive`. A prebuilt `--binary PATH` can be installed with `--with-pod` when its matching `dockair-pod` bundle is adjacent. Python 3 and the stock cached ARM64 kernel, vminit and service images are required; the bundle needs no Swift or Go compiler at runtime. Stock Apple Container remains the default.

Release builds produce an Apple Silicon macOS installer and a per-user archive with the optional pod bundle. Apple Container and the Docker CLI are separate prerequisites. [Install a release](docs/INSTALLATION.md#install-a-release-on-macos) · [Releases](https://github.com/fiztoz/dockair/releases) · [Build a preview or release](docs/RELEASING.md)

## Quick start (without installing)

Requirements: macOS 26+, Apple Silicon, Xcode with Swift 6.2 or newer, Docker CLI, and the signed [Apple Container 1.8.x release](https://github.com/apple/container/releases/tag/1.8.0). Docker Desktop is optional. For Compose projects, verify `docker compose version`. Projects that build images also need `docker buildx version` to work. [Plugin setup](docs/INSTALLATION.md#guided-installation-and-prerequisite-check)

```sh
make build
container system start
./bin/dockair doctor
./bin/dockair start
eval "$(./bin/dockair env)"

docker version
docker run -d --name dockair-web --memory 256m --cpus 1 \
  -p 127.0.0.1:8080:80 python:3.12-alpine \
  sh -c 'mkdir -p /www; echo "Hello from DockAir" > /www/index.html; python3 -m http.server 80 --directory /www'
curl --retry 5 --retry-all-errors --retry-delay 1 http://127.0.0.1:8080
docker logs dockair-web
docker exec dockair-web uname -m
docker rm -f dockair-web

./bin/dockair stop
unset DOCKER_HOST
```

The stock Apple Container 1.8.0 guest includes the upstream exec I/O fix, so no patched guest image is needed for sustained exec traffic; see [Large duplex exec regression](docs/DEVCONTAINERS.md#large-duplex-exec-regression).

If `DOCKER_CONTEXT` is set, unset it before using `DOCKER_HOST`, or pass `docker --host unix:///your/socket/path ...` explicitly. DockAir does not replace Docker's global socket or change your current Docker context.

To keep Docker connected across terminals, create a context once and select it:

```sh
docker context create dockair --description "DockAir Swift gateway" \
  --docker "host=unix://$HOME/.dockair/docker.sock"
unset DOCKER_HOST DOCKER_CONTEXT
docker context use dockair
docker version
```

If the context already exists, skip its creation. For a custom data directory, use that directory's socket path. An error mentioning `/var/run/docker.sock` means Docker is still targeting its default endpoint; `docker context use dockair` selects the saved DockAir endpoint. The runtime and gateway must still be running. Return to the previous endpoint with `docker context use default`, or select another saved context.

For tools that look for `~/.docker/run/docker.sock`, run `dockair user-socket install` with the gateway running. The command links the per-user socket to the selected gateway. An existing socket, file or unregistered link at that path causes installation to stop. Use `dockair user-socket remove` with the same `--socket` or `--data-dir` settings to remove DockAir's link, even after the gateway has stopped.

For clients that open `/var/run/docker.sock` directly, an administrator can opt in after starting the gateway as its normal user. Supply that user's absolute gateway socket path. The command verifies the gateway and installs a symlink without replacing an existing Docker Desktop socket. Access still follows the target socket's filesystem permissions.

```sh
sudo "$(command -v dockair)" system-socket install --socket "$HOME/.dockair/docker.sock"
docker --host unix:///var/run/docker.sock version
```

Use `sudo "$(command -v dockair)" system-socket remove --socket "$HOME/.dockair/docker.sock"` to remove the registered link. The gateway may already be stopped. macOS can clear its run directory at reboot, in which case repeat the install command.

Published ports need Local Network access for Apple's `container-runtime-linux` helper. If macOS requests it, allow access for that helper; its setting is under Privacy & Security → Local Network.

DockAir’s executable, gateway, runtime adapter and unit tests are Swift; existing client verification scripts use JavaScript on Node.js 26, while new verification scripts use TypeScript on Bun. SwiftNIO serves the Docker API; Apple’s `ContainerAPIClient` manages containers, images, networking and sandbox processes over XPC. Classic builds invoke Apple’s Swift `container build` command; Buildx sessions connect to its native BuildKit daemon. Apple Container owns the microVMs. Stopping DockAir leaves running containers intact.

## Commands

| Command | Purpose |
| --- | --- |
| `dockair start` / `serve` | Background / foreground gateway |
| `dockair serve --wait-for-runtime` | Wait in the foreground for Apple Container if the initial XPC connection is interrupted. Does not start Apple Container. |
| `dockair start --host-dns-domain dockair.test` | Serve Compose service names and container names to the Mac. Register the domain once to use those names with ordinary apps. [Mac DNS setup](docs/SERVICE_DNS.md) |
| `dockair stop` / `status` | Stop the gateway / inspect readiness |
| `dockair env` | Print the shell export for this socket |
| `dockair doctor` | Check the host, runtime and Docker CLI |
| `dockair k8s create --name NAME` / `list` / `status` / `kubeconfig` / `delete` | Manage Apple Kubernetes clusters with private kubeconfigs (one node, or one node plus a dedicated worker). [Local Kubernetes](docs/KUBERNETES.md) |
| `dockair k8s start NAME` | Restart a stopped cluster or recover only its dedicated worker. [Start a cluster](docs/KUBERNETES.md#start-a-cluster-after-a-reboot) |
| `dockair k8s doctor NAME` | [Check cluster health](docs/KUBERNETES.md#check-cluster-health) without changes. Add `--repair` to run start recovery and check again. |
| `dockair k8s load NAME IMAGE...` | Copy local ARM64 images into every node of the cluster, so pods can run them without a registry. [Run a local image](docs/KUBERNETES.md#run-a-local-image) |
| `dockair k8s load-balancer NAME SERVICE [-n NAMESPACE] [--ephemeral]` | **New in 0.26.0:** Open [all TCP ports of a LoadBalancer](docs/KUBERNETES.md#open-a-local-loadbalancer) together on `127.0.0.1`, without assigning an external IP. |
| `dockair k8s forward NAME SERVICE [HOST:]PORT [-n NAMESPACE]` | Open a TCP Service on `127.0.0.1` until interrupted or until the cluster is deleted. [Services from the Mac](docs/KUBERNETES.md#reach-services-from-the-mac) |
| `dockair compose up -d --wait` / `down` | Build a missing local service image, start the project and wait for health. Use `up -d --wait --build` after changing a Dockerfile or its inputs. [Runnable example](examples/compose-build/compose.yaml) · [Project options](docs/COMPOSE.md) |
| `dockair compose stop [SERVICE…]` | Stop selected services while retaining their containers, files and volumes. Resume them with `up -d`. [Stop and resume](docs/COMPOSE.md#stop-and-resume-services) |
| `dockair compose restart [--no-deps] [SERVICE…]` | Restart existing containers and the consumers that declare `depends_on.restart: true`. Use `--no-deps` for the named services alone. [Dependency restarts](docs/COMPOSE.md#restart-a-dependency-and-its-consumers) |
| `dockair compose build` | Build the project's local Dockerfiles without starting services. |
| `dockair compose watch [SERVICE...]` | Start the project and apply its `develop.watch` rules as you edit. Use `--no-up` to attach to running services. Ctrl-C leaves them running. [Watch example](examples/compose-watch/README.md) |
| `dockair watch --source DIRECTORY CONTAINER` | Mirror host edits into the opt-in guest. [Vite, Next.js and Nodemon examples](examples/vite-hmr/README.md) |
| `dockair user-socket` / `system-socket` | Install or remove a conventional Docker socket alias |
| `dockair build [native flags] .` | Use all build features supported by the native CLI |
| `dockair buildkit [--worker NAME] [--socket PATH]` | Foreground Buildx remote proxy to a running Apple worker. [Named Rosetta worker for amd64 build steps](docs/BUILDKIT.md#run-an-amd64-dockerfile-step-on-apple-silicon) |
| `dockair sandbox [flags] script.py` | Execute Python in a disposable VM with networking disabled |

Use `--data-dir`, `--socket` and `--container-bin` with gateway commands. The environment equivalents are `DOCKAIR_HOME`, `DOCKAIR_SOCKET` and `DOCKAIR_CONTAINER`. Defaults are `~/.dockair`, `~/.dockair/docker.sock` and `container` from `PATH`. A custom socket needs a private parent directory and a path under 103 bytes on macOS. `dockair build` takes native build flags; select its runtime with `DOCKAIR_CONTAINER`.

`docker pull` displays live aggregate download bytes and completed-blob counts from Apple's image service. Docker renders a progress bar in a terminal; redirected output contains progress lines. Already cached images can finish quickly. Detached runs accept the terminal dimensions sent by Docker even when TTY allocation is disabled.

## Foreground runs and terminals

```sh
docker run --name hello --network none alpine:3.22 echo 'Hello from DockAir'
docker rm hello

printf 'piped input\n' | docker run -i --name echo-input --network none alpine:3.22 cat
docker rm echo-input

docker run -it --name dockair-shell --network none alpine:3.22 sh
```

The shell supports terminal resizing and Ctrl-C. Press Ctrl-P followed by Ctrl-Q to detach while keeping it running, then use `docker attach dockair-shell` to reconnect. Type `exit` to stop it and `docker rm dockair-shell` to remove it. `docker exec -it CONTAINER sh` opens a terminal in an existing running container. Use `--rm` to request removal after exit.

Foreground runs return the guest's exit status. For non-TTY containers started through DockAir, `docker logs` and `docker attach` preserve stdout and stderr, including output recorded while the gateway was offline. TTYs use a single terminal stream. Older runs and workloads started directly by Apple Container expose Apple's combined log under stdout. On Docker CLI 29.8.0, detaching from `docker attach` returns client status 1 and the container continues running.

`docker exec -d CONTAINER COMMAND...` starts a command without keeping a client attached. DockAir acknowledges native startup, drains/discards exec output and retains its exit status for exec inspection. Startup failures are HTTP errors. Detached stdin (`-di`) is not supported; detached TTY without stdin is supported. These exec tasks are canceled when their container is removed or the gateway stops—they are not persistent background services.

Interactive TTY containers started with 0.4.0 keep stdin available across graceful gateway shutdown and gateway crashes. Restart DockAir with the same data directory and Apple Container service, then attach again:

```sh
docker run -dit --name recovery-demo --network none alpine:3.22 sh
./bin/dockair stop
./bin/dockair start
docker attach recovery-demo
```

The existing shell and terminal dimensions survive. Type `exit` to stop it, then `docker rm recovery-demo`. Running containers also regain terminal resize and exit observation automatically. Runs started outside DockAir are discovered by a one-second reconciliation loop when their ownership label still matches DockAir's metadata.

Ordinary `-i` input retains EOF semantics and closes when the gateway stops. Stdin from older gateway versions, externally started runs, and exec sessions cannot be recovered; restart the container through 0.4.0 or newer to enable persistent TTY input. Client connections themselves must reconnect. This recovery depends on the native VM remaining alive and the completed start having been saved in the same data directory.

## Listing recent containers

```sh
docker ps --latest                  # most recently created, including stopped
docker ps --last 5                  # five newest matching containers
docker ps --last 2 --filter label=app=web
docker ps --all --filter before=my-container
docker ps --all --filter since=older-container --filter before=newer-container
docker ps --filter status=exited     # status filters include stopped records
docker ps --all --filter exited=7   # match a known exit code
docker ps --all --filter volume=cache
docker ps --all --filter volume=/workspace
docker ps --all --filter network=my-network
docker ps --all --filter publish=8080
docker ps --all --filter expose=8000-8100/tcp
```

For a running container with `/bin/sh` and `ps`, `docker top my-container` returns its guest process table; `docker top my-container -o pid,ppid,user,args` selects columns where the image's `ps` supports them. The inspection process is excluded. These are **guest PIDs**, not macOS/host PIDs; custom output must retain an unmodified `PID` column, and header remapping is unsupported. See [the process-table limits](docs/COMPATIBILITY.md#deliberate-limits).

Container lists are newest-first. Positive limits include stopped containers and apply after filters but before optional size scans. Zero/negative limits mean no limit; without `--all` or an active `status` filter, the normal running/restarting-only view remains. New records keep millisecond creation times. Equal timestamps (including older whole-second records) use ascending IDs as a stable tie-break, not a reconstruction of lost creation order.

`before` selects entries older than its anchor in that order, and `since` selects newer entries; anchors themselves are excluded. Names, full IDs and unique prefixes resolve against one managed-metadata snapshot, even if the anchor's native container is missing. Bounds run before other filters, limits and size scans, and do not imply `--all`. One effective anchor per direction is supported; aliases for the same record are allowed, but competing anchors return `400`. Combined bounds are an intersection, so equal/crossed bounds return an empty list. Legacy `before`/`since` query parameters are aliases of the filter form.

An active `status` filter includes stopped records even without `--all`. By contrast, `exited=7` filters by a known exit code and still needs `--all`, an active status filter, or a positive limit to include stopped matches. Repeated values within either filter are ORed; different filter groups are ANDed. Unknown exit codes are not guessed from inspect's fallback value.

`volume` matches an exact volume name, resolved bind-source path, or container destination. It does not match prefixes/regular expressions or treat a named volume's private storage path as its name. For bind-path aliases, use the source reported by inspect; filtering does not resolve host paths again. Like `exited`, this filter alone does not imply `--all`.

`network` matches an exact network name or a prefix of the ID shown by `docker network ls` (`dockair-default` for `bridge`); `none` matches by name only. Apple cannot connect or disconnect networks after creation, so created and stopped containers match the networks they were created on, and `docker ps`/`docker inspect` show those networks, without addresses, while stopped. Aliases are not network names. Like `volume`, this filter alone does not imply `--all`.

`publish` matches a published host port and `expose` a container port, written as `PORT` or `START-END` with an optional `/tcp` or `/udp` (default `tcp`). Docker lists ports only while a container runs; DockAir also matches the configured ports of created and stopped containers, whose published host ports stay reserved. As in Docker, a container is included when any of its ports satisfies either filter, so `publish` and `expose` together act as OR. Values containing a host address (`:`) are rejected, and neither filter alone implies `--all`.

`isolation` is accepted and ignored, as on Docker's Linux engine, where isolation applies only to Windows containers. DockAir has no Swarm tasks, so `is-task=true` returns nothing and `is-task=false` changes nothing; its value must be `true`/`1` or `false`/`0`. Every container-list filter key of Docker Engine 26.1 is now accepted.

## Container disk sizes

```sh
docker ps --all --size
docker inspect --size my-container
```

Size is measured only when requested, and list filters are applied before measurement. `SizeRw` and `SizeRootFs` both report Apple's allocated container-bundle bytes (root disk and logs), matching `docker system df`; these are **not separate writable-layer and root-filesystem measurements**, and APFS-cloned blocks can overstate exclusive disk use. Missing/replaced native containers and failed measurements report zero, not proof of an empty filesystem. Plain list/inspect calls omit these fields and perform no size scan.

## Filesystem changes

`docker diff <container>` and docker-py's `Container.diff()` compare a consistent native rootfs snapshot with the container's **original image descriptor**, even if its tag has moved. Added/changed/deleted paths use Moby's generic metadata comparison, not content hashes. Never-started, running and cleanly stopped owned containers are supported; mount contents are excluded.

The isolated inspector requires a cached, unpacked ARM64 Python image. Prepare it explicitly once (this command downloads from the registry):

```sh
container image pull --platform linux/arm64 docker.io/library/python:3.12-alpine
```

Inspection uses private APFS clones, read-only mounts and a network-disabled helper; it never executes target-image files. Running snapshots briefly freeze/thaw the guest filesystem through Apple's native API. Dirty/recovery-required snapshots are refused, not repaired. See [the exact limits and cooperative timeout caveat](docs/COMPATIBILITY.md#filesystem-changes).

## Resource usage and filesystem export

**Since 0.25.0:** Run `dockair resources` for a snapshot of this gateway’s native containers, sorted by name. `MEMORY` and `LIMIT` come from the running guest, not macOS process memory. `BUNDLE` includes the VM root disk and logs, not just changed files. Stopped containers still show disk usage. A dash means unavailable, not zero. Use `dockair resources --json` for integer bytes or `null`. Both the CLI and gateway must support this command.

```sh
docker stats                           # live table for running containers
docker stats --no-stream               # one primed sample
docker export -o rootfs.tar my-container
```

`docker stats` reads Apple's per-container statistics once per second: memory usage and limit, guest CPU time, process count, block I/O and network bytes. CPU% is guest CPU time over wall time, so 100% is one fully used vCPU and a two-vCPU container can reach 200%, as in Docker. Memory is shown without a cache subtraction; packet counters, throttling and per-CPU figures are zero. A named container that is not running reports zeroed values, and `--no-stream` waits about a second to prime its CPU delta. `docker export` writes the root filesystem of a running or stopped container as a tar; running containers are snapshotted first, so the archive is crash-consistent rather than quiesced. It is staged under the DockAir data directory first, which needs free space equal to the archive size, and excludes bind and volume mounts and tmpfs. See the [compatibility contract](docs/COMPATIBILITY.md).

## Image creation-time filters

```sh
docker image ls --filter before=my/app:latest
docker image ls --filter since=my/app:previous --filter label=team=backend
docker image ls --filter until=24h
```

`before` and `since` select images strictly older/newer than a **cached image reference or ID**, not a date. `until` accepts a timestamp or age. Repeated values are ANDed, and anchors resolve from one unfiltered cached catalog even when other filters hide them. No image is pulled and no VM is started. Creation times follow Apple's earliest-variant image-index convention, retaining original OCI nanoseconds for comparison; unknown dates are not invented as epoch observations. See the [exact contract and limits](docs/COMPATIBILITY.md#image-creation-time-filters).

## Image history

```sh
docker image history --no-trunc alpine:3.22
docker history --quiet my/web:latest
```

History reads the cached image's OCI build steps, newest first, without pulling or starting a container. The newest row has the native image ID and its current tags; older rows show `<missing>` because Apple does not provide Docker's parent-image lineage. **Sizes are manifest layer blob bytes (usually compressed), not Docker's per-layer filesystem usage.** Metadata-only steps have size zero. The default is `linux/arm64`, matching image inspection; `--platform` requires an API version above DockAir's 1.45 ceiling. See the [compatibility contract](docs/COMPATIBILITY.md).

## Saving images

```sh
docker image save -o images.tar alpine:3.22 my/web:latest
docker image save -o alpine.tar alpine   # all locally stored alpine references
```

Image saves write an **OCI-layout tar**, not the legacy Docker archive format. An image pulled for one platform is saved with that platform only, and `docker load` restores it under the same image ID. They read already-cached images without pulling or changing the shared image store. Tags, stored repository-qualified digests, image IDs/prefixes and bare repositories are accepted; duplicate selections are removed. An ID selects one existing native reference rather than reconstructing Docker's historical tags. Platform selection is outside the supported Docker API range. The archive is staged privately before streaming, requiring free space under the DockAir data directory at least equal to its size. A save has a five-minute deadline. `docker load` accepts archives up to 32 GiB, spooled to disk. Legacy Docker-engine loading and multiplatform round trips are not certified. See the [compatibility contract](docs/COMPATIBILITY.md).

## Committing containers

```sh
docker commit --change 'CMD ["serve"]' web my/web:snapshot
docker commit web                      # untagged (dangling) image
```

`docker commit` turns a running or stopped container into an image: Apple's root filesystem export becomes one squashed, uncompressed layer over the source image's configuration, loaded into Apple's shared image store. The result does not share layers with the base image, so commits use more store space than Docker's diff layers, and the history has a single entry. Container create-time settings and `--change` instructions (`CMD`, `ENTRYPOINT`, `ENV`, `LABEL`, `EXPOSE`, `VOLUME`, `WORKDIR`, `USER`, `STOPSIGNAL`) are merged over the image configuration with Docker's rules, and the Entrypoint/Cmd split is preserved. `--pause` is accepted but has no effect: Apple has no pause primitive, so a running container is disk-snapshotted and the image is crash-consistent rather than quiesced. Bind and volume mounts and tmpfs are not included. Untagged commits are stored as `dockair.invalid/committed@<digest>` and show as dangling images. Staging needs free space of about twice the root filesystem under the DockAir data directory, and other mutations wait while the export and load run. See the [compatibility contract](docs/COMPATIBILITY.md).

## Exit status

DockAir observes exits through Apple’s Swift process client and saves the result:

```sh
docker run -d --name exit-demo --network none alpine:3.22 sh -c 'sleep 1; exit 23'
docker wait exit-demo                  # prints 23
docker inspect -f '{{.State.ExitCode}}' exit-demo
docker rm exit-demo
```

DockAir resumes observation of runs that remain alive after a gateway restart. A run whose exit was missed (for example, one that finishes while DockAir is stopped) still has an unknown exit code. DockAir reports this explicitly; it does not reconstruct historical native events.

## Watching resource events

To follow exec sessions on one container, use `docker events --filter container=my-app --filter event=exec_create --filter event=exec_start --filter event=exec_die --format '{{json .}}'`. `Actor.ID` is the container ID; `Actor.Attributes.execID` identifies the individual session. A completed session reports its exit code on `exec_die`. The event publisher does not copy the exec command or environment into the stream.

```sh
docker events --since 5m --filter event=health_status --filter container=my-app
docker events --since 5m --filter type=network --filter network=my-project
docker events --filter type=volume --filter volume=cache- --filter scope=local
```

Use `event=health_status` to watch all health transitions, or `--filter 'event=health_status: unhealthy'` for just the unhealthy transition.

`container`, `network` and `volume` selectors match prefixes of the actor ID or its recorded name. `docker events --filter image=alpine` instead matches an exact recorded value or its familiar repository name (for example, `docker.io/library/alpine:3.22`); `image=alp` is not a prefix search. Add `type=network` or `type=volume` when you want only that event type; different resource types can share a name. `--since` replays matching events still in the gateway’s 256-event history before following live events. Only matching live events use your listener’s 64-event buffer; a busy, unrelated workload cannot fill it.

To watch completed container, network, image, and volume prune calls without removing anything, run `docker events --filter event=prune --format '{{.Type}} {{.Actor.Attributes.reclaimed}}'`. Each successful batch emits one summary, even if it deleted nothing. Container and network summaries report `0`; for images the byte count is from store-wide garbage collection, so it can be nonzero even when no image was untagged.

## Container cleanup

`docker container prune` removes quiescent created, stopped and stale/missing-native containers managed by DockAir. Prefer a label selector and retain Docker's confirmation prompt:

```sh
docker container prune --filter 'label=purpose=local-dev' --filter 'until=24h'
```

Running/transitional containers, pending restarts, active exit observations and replaced native ownership are skipped. Named and anonymous volumes are retained. `label`, `label!` and `until` filters are supported. `until` selects creation times at or before one cutoff, using a duration such as `24h`, a Unix timestamp or a calendar timestamp; it is not a last-exit filter. Invalid cutoffs are rejected before deletion, and unknown creation timestamps are retained when filtering by age. All positive label conditions must match; a negative group excludes containers matching every condition in that group. Reclaimed bytes are not measured (`SpaceReclaimed: 0`). A failure stops the batch without undoing earlier removals. `docker system prune` runs the container, network and dangling-image steps (volumes only with `--volumes`); see [image cleanup](#image-cleanup) for its build-cache step. See the [compatibility contract](docs/COMPATIBILITY.md).

## Volume cleanup

To monitor cleanup without removing anything, run `docker events --filter type=volume --filter event=prune --format '{{.Actor.Attributes.reclaimed}}'`. Each completed volume prune reports the same byte count as its API response, including `0` when nothing was removed.

Use `docker volume ls --filter dangling=true` to list unreferenced volumes without removing them, including both named and anonymous volumes. `dangling=false` lists volumes referenced by at least one container; a stopped container still counts. Listing is not a preview of default prune, which also checks whether the volume is anonymous.

`docker volume prune` removes DockAir-brokered volumes that no container record references, including created, stopped and never-started containers. Prefer a label selector and retain Docker's confirmation prompt:

```sh
docker volume prune --filter 'label=purpose=local-dev'
docker volume prune --all --filter 'label=purpose=local-dev'
```

With API 1.42+ (and unversioned paths), the default removes only anonymous volumes, identified by Moby's `com.docker.volume.anonymous` label; `--all` includes named volumes. API 1.41 clients prune every unused volume. New anonymous volumes from `-v /path`, image `VOLUME` declarations, `Volumes` configuration and unnamed `docker volume create` carry that label. Anonymous volumes created by earlier DockAir versions lack it and are retained by default; remove them with `--all` or `docker volume rm`. `label`, `label!` and `all` filters are supported with the same label semantics as container prune; other filters such as `until` and `dangling` are rejected before deletion. `SpaceReclaimed` is the allocated size of each removed volume's backing, measured before removal. Removal is sequential and not transactional: a failure stops the batch without restoring earlier removals, and removed data cannot be recovered. See the [compatibility contract](docs/COMPATIBILITY.md).

## Network cleanup

Use `docker network ls --filter dangling=true` to list unused visible custom networks without removing anything. Created or stopped workloads retain their memberships. This is a point-in-time observation, not a guarantee that a later prune will remove those networks.

`docker network prune` removes DockAir-created custom networks that nothing uses. Prefer a label selector and retain Docker's confirmation prompt:

```sh
docker network prune --filter 'label=purpose=local-dev' --filter 'until=24h'
```

The default bridge is never removed. A network is retained while any DockAir container record references it, including created and stopped containers (Apple attaches networks at creation, so a stopped container could not start without it), or while any native Apple container is attached, including one started outside DockAir. Its own DNS helper does not count and is removed with it. `label`, `label!` and `until` filters use the same semantics as container prune, with `until` comparing the network's creation time; other filters such as `dangling` are rejected before deletion. Native deletion requires DockAir's ownership label: if a same-named network was replaced outside DockAir, only DockAir's stale record and DNS helper are removed and the foreign network keeps running (`docker network rm` behaves the same). Removal is sequential and not transactional: a failure stops the batch without restoring earlier removals. See the [compatibility contract](docs/COMPATIBILITY.md).

## Image cleanup

`docker image prune` removes unused images from Apple's shared image store. Prefer a narrow selector and retain Docker's confirmation prompt:

```sh
docker image prune
docker image prune -a --filter 'until=720h'
```

Warning: that store is shared with Apple's `container` CLI, so `-a` also removes images that CLI pulled or built and that no container currently uses. Untagging is not undone by a later failure, and removed images must be pulled again.

The default (`dangling=true`) selects images whose references all lack a tag, including digest-only references such as `redis@sha256:...`, as Docker and Apple's `container image prune` do; this also changes `docker images --filter dangling=true` output. `-a` (`dangling=false`) selects every unused image. References are grouped by Docker image ID (index digest) and every reference of a selected image is untagged. Images used by any native container, running or stopped (DockAir or Apple CLI containers, DockAir helpers and the builder), are never selected, and one used reference keeps all references of that digest. The configured init and builder images, and any tag under `ghcr.io/apple/containerization/vminit` or `ghcr.io/apple/container-builder-shim/builder`, are also protected; Apple's own `container image prune -a` does not protect them. `label`, `label!` and `until` use container prune semantics, matched against the image's configuration labels and its `created` time (not pull time); images without `created` are retained when filtering by age. `dangling` accepts only `1`, `true`, `0` and `false`; conflicting or other values return `400`, and other filters such as `reference` return `501`, before any effect. `SpaceReclaimed` is the bytes Apple's store-wide orphan collection frees after untagging, so it can include content orphaned earlier by `docker rmi` or Apple CLI deletions and can be nonzero when no image was deleted. Removal is sequential and not transactional: a failure stops the batch after a best-effort collection without restoring earlier untags. With all four prune endpoints present, `docker system prune` completes its container, network and image steps (volumes only with `--volumes`). Its build-cache step uses `POST /build/prune`, which prunes Apple's builder cache through the builder's own `buildctl`; with Buildx installed, `docker builder prune` reaches the same cache over BuildKit's API. See the [compatibility contract](docs/COMPATIBILITY.md).

## Disk usage

```sh
docker system df
docker system df -v
```

`docker system df` reports images, containers, local volumes and build cache from Apple's own accounting, as `GET /system/df` in the legacy response shape that the Docker CLI derives its totals, active counts and reclaimable space from. Image sizes come from Apple's image store, which counts allocated content blobs and the unpacked per-image snapshots that Apple creates for each image, so they are on-disk bytes and are larger than the compressed layer sizes Docker shows. The image total is Apple's whole allocated store, including orphaned content that `docker image prune` reclaims; the CLI's reclaimable figure covers only images no container uses and therefore excludes that orphaned content (Apple's own `container system df` includes it). `docker system df -v` lists each image with its footprint, the share it has in common with other images and the number of containers (including Apple CLI containers and the builder) that use it. Per-image figures need two store scans per image ID plus one baseline, so a store with many images takes a few seconds. Container sizes are the allocated bytes of Apple's container bundle (root disk and logs); because of APFS clones this is an upper bound on Docker's writable-layer size, and containers that are missing or no longer owned report 0. Volume sizes are the allocated bytes of the backing sparse ext4 image or host directory, with the number of DockAir containers referencing the volume. Build cache comes from Apple's builder VM through its `buildctl du` and is empty while the builder is stopped. `POST /build/prune` (`docker system prune`, Docker API clients) prunes it with Moby's `all`, `keep-storage` and filter semantics. See the [compatibility contract](docs/COMPATIBILITY.md).

## Restart policies, health checks and Compose

```sh
docker run -d --name supervised --network none --restart on-failure:3 \
  --health-cmd 'test -f /tmp/ready' --health-interval 1s --health-retries 2 \
  alpine:3.22 sh -c 'touch /tmp/ready; exec sleep 300'
docker inspect -f '{{.State.Health.Status}}' supervised
docker ps --filter health=healthy
# Change only the restart policy, without restarting/recreating the guest:
docker update --restart=unless-stopped supervised
docker inspect -f '{{json .HostConfig.RestartPolicy}}' supervised
docker rm -f supervised

# Two services using a shared volume and a service_healthy dependency:
docker compose -p dockair-demo -f examples/compose-dockair/compose.yaml up -d --wait
docker compose -p dockair-demo -f examples/compose-dockair/compose.yaml exec reader cat /data/ready
docker compose -p dockair-demo -f examples/compose-dockair/compose.yaml down -v
```

`no`, `on-failure[:max-retries]`, `always` and `unless-stopped` policies are supported. Manual stop or kill suppresses retries until an explicit start; `always` also resumes after the gateway restarts. Failed runs retry with increasing delays, capped at 60 seconds. Inspection reports restart state and count. `docker wait` waits through automatic retries for the final exit; foreground attachment follows a single run.

`docker update --restart=…` changes the stored policy for an existing owned container. Running workloads keep their native run; later exits use the new policy. Already-pending retries are rechecked, but updating does not start a stopped container, rearm an exhausted retry or clear a manual stop. Retry counts and backoff are preserved. Only restart-policy updates are supported: CPU, memory and other resource changes return explicit errors, and mixed requests cannot partially change the policy. Containers created with `--rm` cannot acquire an automatic restart policy.

Health checks support `CMD`, `CMD-SHELL`, intervals, timeouts, retry counts and startup grace. Exec startup has a separate 30-second budget; the configured health timeout begins when the command starts. Image `HEALTHCHECK` defaults are inherited; `--no-healthcheck` disables them. Health status changes appear in inspection, `docker ps` and live events. An unhealthy check does not itself restart the container. Health history is bounded and resets when the gateway reconnects.

The shared-volume example above uses `network_mode: none`. For service-to-service HTTP over a default Compose network:

```sh
docker compose -p dockair-dns -f examples/compose-dns/compose.yaml up -d --wait
docker compose -p dockair-dns -f examples/compose-dns/compose.yaml exec -T reader wget -qO- http://api.internal:8080/
docker compose -p dockair-dns -f examples/compose-dns/compose.yaml down
```

DockAir-created networks resolve container names, short IDs and aliases, including shared aliases. Each managed network used by a workload starts a 256 MiB, one-vCPU CoreDNS helper VM, including secondary attachments. Removing the network removes its helper. A started container's name resolves once its start returns; other changes converge within a few seconds. Helpers survive gateway shutdown with their last published records and recover after restart. See [service DNS behavior and limits](docs/SERVICE_DNS.md) and the exact [Compose verification matrix](docs/COMPOSE.md).

For a complete build-and-edit workflow, the [Compose development example](examples/compose-development/README.md) builds a Python HTTP app, mounts its source from the host and connects to PostgreSQL by service name. Its verifier checks host edits, app recreation and database persistence across `down`/`up` with a Linux ext4 volume.

The build-free [web app + PostgreSQL + Redis stack](examples/compose-stack/README.md) runs from cached images only. Compose Watch delivers its code and SQL migrations; a small dev server reloads the app and applies new migrations once, without restarting the container. Its verifier also covers app and gateway restarts, Redis caching and persistence of both stores across `down`/`up`.

The separate opt-in [Compose Watch rebuild fixture](examples/compose-rebuild/README.md) verifies a baked file change rebuilding the app image and replacing only the app, while PostgreSQL/Redis identities and seeded data survive. Unlike the build-free profile, it requires an already-running BuildKit builder and writes its shared cache.

The [two-network example](examples/compose-multinet/README.md) connects one client to frontend and backend services:

```sh
docker compose -p dockair-multi -f examples/compose-multinet/compose.yaml up -d --wait
docker compose -p dockair-multi -f examples/compose-multinet/compose.yaml exec -T client wget -qO- http://backend.internal:8080/
docker compose -p dockair-multi -f examples/compose-multinet/compose.yaml down --timeout 1
```

A container can use up to four interfaces across the built-in bridge and DockAir-created networks. Use `docker network connect --alias api NETWORK CONTAINER` between `docker create` and the first `docker start`. A peer on that network can then reach the service as `api`. After the first start, recreate the container to change its networks.

## Shared volumes

```sh
docker volume create shared
docker run -d --name writer --memory 256m --cpus 1 \
  -v shared:/data alpine:3.22 sleep 300
docker run -d --name reader --memory 256m --cpus 1 \
  -v shared:/data:ro alpine:3.22 sleep 300
docker exec writer sh -c 'echo shared-data > /data/proof.txt'
docker exec reader cat /data/proof.txt
docker rm -f writer reader
docker volume rm shared
```

New anonymous volumes, including image-declared volumes, use sparse journaled ext4 disks with Linux `chown`/`chmod` semantics. A named volume created without options (Compose's `db_data:` included) becomes one of those disks at its first mount when it is mounted at an image-declared data path, such as PostgreSQL's `/var/lib/postgresql/data`; otherwise it stays a host directory in `~/.dockair/volumes/NAME/_data` that several running VMs can share, with host filesystem permissions and no guest ownership changes. `--opt type=directory` keeps a host directory. Existing volumes retain their backing.

To size or choose ext4 up front:

```sh
docker volume create --opt type=ext4 --opt size=4G postgres-data
docker run -d --name postgres --memory 512m --cpus 1 \
  -e POSTGRES_PASSWORD=local-dev -v postgres-data:/var/lib/postgresql/data \
  postgres:17.6-alpine
```

Several containers may reference an ext4 volume, but only one may run at a time; starting another returns `409` until the first stops. Volume removal is refused while any managed container references it. The first container created with a new volume copies the image's content at the destination into it, as Docker does, so a `/app/node_modules` volume gets the image's modules. See [Linux volume sizing, persistence and limits](docs/LINUX_VOLUMES.md).

## Copying files

Copy files or directories to and from a running, created or stopped container:

```sh
docker cp ./config.json my-container:/tmp/config.json
docker cp my-container:/tmp/config.json ./downloaded.json
docker cp ./assets my-container:/tmp/assets
docker cp my-container:/tmp/assets/. ./downloaded-assets
```

Running-container copies need `/bin/sh` and GNU/BusyBox `stat` in the image, plus `find` and `tar` to download; uploads into images without `tar` (UBI-minimal, for example) fall back to `cat`, `mkdir` and `chmod`, one exec per entry. Alpine and UBI-minimal are covered by native tests. Transfers run as guest root and preserve ordinary permission bits and modification times. They are capped at 512 MiB per encoded/expanded archive, 100,000 uploaded tar entries and five minutes. Uploads reject links, special files, traversal, newline filenames and permissions that make staging unreadable to the gateway user. Source symlinks (including path components), special files and upload ownership preservation (`docker cp -a`) are unsupported. Created/stopped copies use a temporary 256 MiB Alpine helper and require same-volume APFS cloning between DockAir state and native storage. They cover the image/root filesystem only: mounted volumes, tmpfs and generated system paths are excluded, and read-only root filesystems reject uploads. The target stays stopped and keeps its logs and exit history. See the [archive contract](docs/COMPATIBILITY.md).

## Builds and sandboxing

Buildx's Docker driver uses the ordinary DockAir socket and loads tagged images by default:

```sh
./bin/dockair start
eval "$(./bin/dockair env)"
docker buildx build -t my-app:dev .
# Explicitly select BuildKit when using Docker's build alias:
DOCKER_BUILDKIT=1 docker build -t my-app:dev .
docker image inspect my-app:dev
```

On Apple Silicon with Rosetta available, the same Docker driver can write a two-platform OCI archive or load an index into Apple's image store. These commands use a project with a Dockerfile that supports both platforms.

```sh
docker buildx build --builder default --platform linux/arm64,linux/amd64 --output type=oci,dest=./app.oci.tar .
docker buildx build --builder default --platform linux/arm64,linux/amd64 --load -t my-app:dev .
docker run --rm --platform linux/amd64 my-app:dev
```

To publish in one command, sign in to the registry with the Docker CLI and
use its repository name as the tag. Buildx forwards the credential helper
through its build session. Replace the example registry and repository with
one you can push to.

```sh
docker login registry.example.com
docker buildx build --builder default --platform linux/arm64,linux/amd64 --push -t registry.example.com/team/my-app:dev .
```

DockAir Compose also supports `build.platforms: [linux/arm64, linux/amd64]`.
Two services can select different architectures from one locally built tag.
[Compose example](docs/COMPOSE.md#build-one-tag-for-arm64-and-amd64)

The native check ran both architectures after a default tagged build and after explicit `--load`. It checked the archive's executables, the default build's per-platform provenance, and the index digest in `--iidfile`. Single-platform builds also cover context and secret transfer, local output and tagged or exact-digest local bases. DockAir starts a stopped builder on demand. One solve can load a tagged image while also writing a tar or local directory. The remote driver can export a local cache for a fresh worker to reuse. [BuildKit support and limits](docs/BUILDKIT.md)

The separate remote-driver endpoint remains available:

```sh
container builder start
./bin/dockair buildkit

# In another terminal, start and select DockAir's Docker HTTP gateway:
./bin/dockair start
eval "$(./bin/dockair env)"
docker buildx create --name dockair-native --driver remote \
  "unix://$HOME/.dockair/buildkit.sock"
docker buildx build --builder dockair-native --load -t my-app:dev .
docker image inspect my-app:dev
```

Buildx sends its own build contexts and sessions; secret mounts, local/OCI output, `--load` and the remote driver's `default-load=true` option have native coverage. Loaded images enter Apple's shared image store and can run through DockAir. Imports accept OCI-layout tar/gzip archives, including BuildKit's Docker export, with 32 GiB upload (spooled to disk), expanded and repacked limits, 100,000 entries and a five-minute native import timeout. Classic Docker archives (`manifest.json`) load through `docker load`; the Docker v1 `repositories` format remains unsupported. The proxy runs in the foreground and leaves Apple's builder running when stopped. See [BuildKit setup, exports and limits](docs/BUILDKIT.md).

```sh
# Docker's classic build API, translated to Apple's BuildKit-backed builder:
DOCKER_BUILDKIT=0 docker build -t my-app:dev .

# Native build features such as secret/SSH forwarding:
./bin/dockair build --secret id=token,src=./token.txt -t my-app:dev .

# No network and a read-only mount containing only the submitted script:
./bin/dockair sandbox --timeout 10s --memory 512M --cpus 2 script.py
```

Sandbox timeout includes image preparation. Cancellation kills the guest process and cleanup explicitly deletes its VM; an outstanding native image-preparation request can delay completion until Apple’s service returns. Pre-pull the image with `container image pull python:3.12-alpine` for repeat runs. DockAir explicitly removes the named sandbox after completion, timeout or interruption using a separate cleanup task. No GPU or host AI endpoint is exposed by this profile.

For private registries, use `docker login --username USER REGISTRY` with a password or access token. Docker stores the credential in its configured helper and supplies it to DockAir for HTTPS pull, push and builds from private base images. Docker CLI 29.10 also sends this credential format after Hub device login. DockAir checks the registry address for each transfer. When Docker supplies no credential, Apple Container uses its existing native registry login.

If your credential helper returns an Engine `IdentityToken` or your client supplies a pre-issued `RegistryToken`, start the gateway with `DOCKAIR_ORAS` set to the absolute path of a trusted ORAS 1.4.x or 1.5.x executable. This optional setting applies when the gateway process starts. The stock Apple runtime handles the local image and container lifecycle in either configuration. [Registry authentication and issuer limits](docs/COMPATIBILITY.md#deliberate-limits)

Containers created with `--rm` are removed after exit and native VM teardown, along with unused anonymous volumes. Named volumes remain. Removal runs on the gateway's reconciliation loop; if the gateway is offline, it resumes when the same data directory is reopened. Restart policies cannot be combined with `--rm`.

## Testcontainers

The [.NET 4.17.0 slice](docs/TESTCONTAINERS.md#testcontainers-for-net) verifies generic lifecycle, file copying, exec, network aliases, one-shot exit, PostgreSQL/Redis modules and default privileged Ryuk 0.14.0 cleanup. It requires .NET 10 and uses untimestamped log reads; arbitrary log time filtering and all-module compatibility are not implied. The same matrix documents the verified Go, Java and Python slices.

Node.js Testcontainers **12.1.0** has native coverage for a `GenericContainer` HTTP service with explicit and automatic TCP/UDP host ports, concurrent services, environment/resource settings, exec streams/exit codes, file injection before startup, running-container copies and explicit stop/removal. Ryuk **0.14.0** also has native coverage for cleanup after client exit or SIGKILL. Select DockAir with `dockair env` and leave `TESTCONTAINERS_RYUK_DISABLED` and `TESTCONTAINERS_RYUK_PRIVILEGED` unset. The native HTTP and Ryuk cleanup test passes with automatic host selection. The IPv4 UDP examples explicitly set `TESTCONTAINERS_HOST_OVERRIDE=127.0.0.1`. Use `.withExposedPorts(8080)` for an automatically assigned host port. The gateway must remain available while Ryuk cleans up.

PostgreSQL and Redis modules **12.1.0** use their default data paths on new anonymous ext4 volumes. Dev Containers CLI **0.89.0** covers image-based startup and Dockerfile builds, local and public registry Features, two official templates, digest locking, workspace sharing, lifecycle commands, environment, exec and restart. Selected registry builds pass, and a fresh Ubuntu base with 155.71 MB and 74.30 MB layers completed through the Docker driver. The UID harness now verifies both published and local image bases, including the CLI-generated UID image, home ownership and non-root workspace writes. CLI 0.89.0 disables automatic UID rewriting on macOS; its Linux-host branch is exercised only with a disposable test preloader. VS Code **1.140.0** with Dev Containers **0.469.0** has terminal, repeated editor-save, window-reload and guest-loopback HTTP forwarding coverage. An ordinary-launch 2 GiB replay passes all five editor-ready stages and a ten-minute soak with six fresh saves and two further gateway restarts on the unchanged VM. Earlier intermittent and 512 MiB pending-save failures remain documented; these bounded passes do not establish all-day IDE reliability. See the [Testcontainers matrix and database settings](docs/TESTCONTAINERS.md) and [Dev Containers setup and limits](docs/DEVCONTAINERS.md).

Follow-up checks separated covered-window timer delays from a guest I/O deadlock. The deadlock affected the stock Containerization 0.42.0 guest and is fixed upstream in 0.47.0+; the stock Apple Container 1.6.0 guest passes the duplex stress through DockAir and directly through Apple (24 rounds each), and the 0.42.0 patch tooling was removed. See [the stream regression history and results](docs/DEVCONTAINERS.md#large-duplex-exec-regression). The 15-minute IDE API soak passed with the earlier 0.42.0 patched guest and again on the stock 1.7.1 guest on 2026-11-16; the fully enabled native matrix (build, Dev Containers, Testcontainers and Compose groups; 31 tests) passed concurrently in 110.6 s on 1.6.0 with the stock guest on 2026-10-22. A separate host `VMNET_FAILURE`/NO-CARRIER condition recovered after restarting the native services. The earlier 28-native-case development run (builds, Compose, Dev Containers and Testcontainers) used the patched 0.42.0 guest. A later fresh 512 MiB API run also passed two timed gateway outages with the scoped reconnect client. An accumulated-state client-relaunch run failed responsiveness checks; all-day and repeated-client low-memory reliability remain unresolved. See the [automated API recovery check](docs/DEVCONTAINERS.md#automated-api-recovery-check) for the exact boundary.

## Development and verification

Existing scripts and regressions use **JavaScript on Node.js 26**, with Node's built-in `node:test` runner and the same Node executable for helper subprocesses. New verification scripts and tests use **TypeScript on Bun**; CI pins Bun **1.4.4**. `.nvmrc` selects Node 26 locally (`nvm use`) and in CI. Both runtimes are required for `make check`; no npm install, editor, native VM or running builder is required for the offline suite. `make test` invokes the Swift suite; its optional real-client checks use installed CLIs. `make check-syntax` validates tracked JavaScript with Node's parse-only `--check`, rejecting other runtimes before enumerating files. `make test-scripts` runs that preflight, the JavaScript tests, and `bun test scripts/tests/*.test.ts`. Override the executable with `BUN=/path/to/bun` if needed.

`make test` and `make check` limit local Swift Testing parallelism to eight on toolchains advertising `--experimental-maximum-parallelization-width`, with a serial fallback. `JOBS` controls compilation only. Explicit scheduling in `SWIFT_TEST_FLAGS` takes precedence; CI uses `--no-parallel`. The tests still exercise their own concurrent clients.

**Native-test scope matters:** the unfiltered native suite below is not a read-only check. It can pull missing images, and `nativeImagePrunePrimitivesUntagOneExactReference` performs garbage collection of unreferenced blobs in Apple's shared image store. Build-enabled tests also use the shared builder/cache. When existing resources must remain unchanged, use an explicitly selected, cached-image batch instead; see the [scoped native verification record](docs/VERIFICATION.md#scoped-native-continuation-after-guided-installation).

```sh
make check          # Swift formatting/tests and offline Node 26 + TypeScript/Bun tests
make build          # bin/dockair

# Real Docker CLI / Apple microVM tests (the Apple service must be running):
DOCKAIR_TEST_RUNTIME="$(command -v container)" \
  make test-native

# Also exercise real Dockerfile builds and Buildx sessions:
container builder start
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_BUILD=1 \
  make test-native

# Check 48 immediate-exit guests across four concurrent private gateways:
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_STRESS=1 \
  make check FILTER=nativeConcurrentShortRuns

# Pinned Node.js Testcontainers integration:
npm ci --prefix examples/testcontainers --ignore-scripts
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_TESTCONTAINERS=1 \
  make check FILTER=nativeTestcontainersNode
```

With `DOCKAIR_TEST_STRESS=1` and no `FILTER`, `make test-native` runs the short-run stress test in its own pass after the other native tests: overlapping that load generator with the whole fully enabled matrix intermittently exceeded Apple's XPC timeouts on a 16 GiB, 10-core Mac. The image-retag race test runs only alone, with `DOCKAIR_TEST_IMAGE_RETAG=1`, because its 12-create burst starves concurrent tests behind Apple's single container-service lock.

Default tests use a fixture runtime and exercise the real Docker CLI when installed. Full Xcode is needed for Swift Testing; `make` selects `/Applications/Xcode.app` when available without changing your global developer setting. Native tests create temporary containers and networks and clean them up; pulled Alpine, Python and CoreDNS images remain cached. Tests need permission to bind local Unix sockets. See [verification results](docs/VERIFICATION.md) and [implementation architecture](docs/IMPLEMENTATION.md).

## Next milestones

**Core features first.** Prioritize everyday Docker compatibility, lifecycle correctness and short deterministic regression checks. All-day/long-run soak work is deferred until the core is near mature; it is not a prerequisite for the next implementation slices.

1. Complete common container/exec workflows and harden startup, cancellation, shutdown and resource-ownership behavior, with explicit errors for unsupported options.
2. Broader Buildx image-store integration and legacy builder-v2 REST clients beyond the verified tagged local-base workflow.
3. Live network attachment changes when Apple exposes a supported update API.
4. Once those core workflows are mature, revisit all-day and repeated-client low-memory IDE recovery on a dedicated Apple Silicon test host. Retain the failed accumulated-state replay as unresolved; do not treat fresh-guest passes as a substitute.
5. Optional host inference integration, filesystem notifications and measured VM resource management.

No claim of complete Docker compatibility, zero memory use, fixed boot latency or unbreakable sandboxing is made by this implementation.

## License

DockAir is licensed under the [Apache License 2.0](LICENSE). Copyright is in [NOTICE](NOTICE).

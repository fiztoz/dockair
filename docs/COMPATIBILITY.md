# DockAir 0.6.1 compatibility contract

Target: Apple Container **1.3.x**, Docker Engine API **1.41–1.45**, macOS 26+ on Apple Silicon. The Swift adapter links Apple Container 1.3.1 and checks the running service version through XPC before starting. Newer runtime APIs require verification before changing this guard.

## Supported surface

| Area | Implemented behavior |
| --- | --- |
| Engine | `GET/HEAD /_ping`, `/version`, `/info`; API version negotiation; `/info` image and container counts |
| Containers | Create, list, inspect, start, stop, restart, kill, remove; names and unique ID prefixes; missing native VMs are listed as `dead` |
| Run | Detached and foreground runs; `-i` stdin, `-t` PTYs and `-it` shells; explicit host port bindings, whole vCPUs, memory, env, command, entrypoint, user, working directory, labels, capabilities, read-only rootfs, DNS options, tmpfs, shared memory and init |
| Logs | Replay/follow and tail; upstream combines stdout and stderr, so stored logs are framed as stdout |
| Attach / TTY | HTTP socket upgrade, pre-start attachment, live output, stdin half-close, detach/reattach, custom detach keys, terminal resize and persistent TTY stdin across gateway restarts |
| Exec | Noninteractive and interactive commands; raw TTY output or stdout/stderr multiplexing; resize, stdin and exit codes; in-memory exec inspection |
| Images | List, inspect by reference or ID, pull with live aggregate byte/blob progress, tag, push, remove; native registry credentials |
| Build | Legacy `POST /build`, regular-file tar/gzip contexts, tags, build args, labels, target, platform, pull and no-cache |
| Volumes | Create, list, inspect and remove; host directory broker; anonymous mounts; reference checks and persistence |
| Networks | Bridge list/create/inspect/delete; host-only networks; optional IPv4 subnet; default or one named network per container; network-scoped container names, short IDs and aliases on DockAir-created networks |
| Supervision | Restart policies, retry limits/backoff, health probes, inherited image health checks, health inspection/filtering/events |
| Events | Live gateway events plus starts and exits of reconciled owned native runs; slow subscribers are disconnected |
| Filters | Array and boolean-set encodings; supported fields validated explicitly |
| Sandbox CLI | Disposable Python workload, network `none`, read-only script directory, CPU/memory/time limits, explicit cleanup |

Only containers created by DockAir are exposed for Docker lifecycle operations. Image storage is shared with the selected Apple Container service. The native default network and DockAir-created networks are visible. Keep each DockAir data directory with the runtime it manages.

## Deliberate limits

- **Gateway shutdown:** stops accepting connections, cancels HTTP requests and closes client sockets, then waits for response tasks to finish before stopping SwiftNIO. This includes work whose client has already disconnected. Running containers and persistent TTY input survive. A native operation that does not promptly honor cancellation can delay graceful shutdown until it returns.
- **Terminal lifetime:** interactive TTY runs started with 0.4.0 preserve stdin across graceful gateway shutdown and gateway crashes. Recovery requires the surviving native VM, the same data directory and a saved matching run. Running owned containers regain resize and exit observation, including older runs. Stdin from older versions, externally started runs, ordinary non-TTY input, and exec sessions cannot be recovered. Stopping the gateway disconnects clients; they must reconnect. Ordinary stdin still closes on shutdown, and `StdinOnce` closes non-TTY stdin on EOF/disconnect. TTY detach preserves input. Only one native run is followed per attachment. Docker CLI handles its own detach keys and can return status 1 when detaching from `docker attach` (observed with 29.8.0). Detached exec (`docker exec -d`), WebSocket attach, and automatic container removal (`--rm`) remain unsupported.
- **Exit status and wait:** native process waits observe runs started through DockAir or recovered at startup/periodic reconciliation, and completed exit codes are persisted. `/wait` supports `not-running` (waits through automatic retries) and `next-exit` (one run), including registration before a container starts. Native runs are reconciled once per second; waits during a pending run change can return `503`. Interrupted observations fail waiting clients and retry live runs. Exits missed while the gateway is offline or between snapshots remain unknown: inspection reports `ExitCode: -1`, and wait returns `501` when observation is unavailable. A native VM deleted outside DockAir is inspectable as `dead` until `docker rm`. Kill of a stopped container returns `409`. Unforced removal after a confirmed exit waits up to five seconds for native VM teardown, then returns `503` if teardown is still pending; it refuses a changed native run. Exec status is kept in memory until restart or eviction. OOM attribution is not available.
- **Restart policies:** `no`, `on-failure`, `always` and `unless-stopped`, with bounded `on-failure` retries, persisted manual-stop state and restart attempt counts. Retries wait for native teardown and run on the one-second reconciliation loop, with exponential delay from 100ms to 60s; a run lasting at least 10s resets the delay. Explicit start resets the count. Stop and kill suppress retries; gateway restart clears suppression for `always`, preserves it for `unless-stopped`, and does not restart stopped `on-failure` containers. Only previously started, owned native resources are eligible; missing VMs are not recreated and missed exit codes are not fabricated. Policies on existing containers cannot be changed with `docker update`. A completion that cannot be saved does not schedule a restart; wait can still return the in-memory result. Persisting each attempt is required before launching it.
- **Health checks:** explicit and inherited image checks; `CMD`, `CMD-SHELL` (image shell or `/bin/sh -c`), `NONE`, interval/timeout/retries, start period and start interval. Defaults are 30s interval/timeout, three failures and 5s start interval during grace. Probes run inside the VM with its user, environment and working directory. Timeouts cancel only the probe; upstream XPC cancellation may delay cleanup, and that delay prevents overlapping probes. The timeout includes native exec startup. Inspection keeps the latest five results, up to 4096 output bytes each. Health state/history are in memory and reset to `starting` on reconnect. Unhealthy status never directly triggers a restart.
- **Compose:** tested subsets cover both `network_mode: none` with shared named volumes and default networking with service DNS, health checks and `depends_on: service_healthy`; see the [versioned matrix](COMPOSE.md). General Compose compatibility is not claimed.
- **Networking:** no host mode, multiple networks, dynamic port allocation, network connect/disconnect, static IPs or guest `host.docker.internal` synthesis. Published host ports require explicit IPv4 addresses/ports (empty address means `0.0.0.0`). Network inspection lists managed members. Deleting a network that still has managed containers returns `409`. Optional IPAM `Gateway` is accepted and ignored; Apple assigns the gateway from the subnet. `linux/amd64` creates enable Rosetta.
- **Service DNS:** one 256 MiB, one-vCPU CoreDNS helper per used managed network. IPv4 answers support container names, short IDs, dotted aliases and shared aliases; local AAAA queries return NODATA. Updates converge over reconciliation and configuration reload (typically a few seconds), with one-second TTLs. Helpers and their last records survive gateway shutdown; offline lifecycle changes wait for recovery. Resolver files are read-only guest mounts and follow helper IPv4 changes without replacing their exported inodes. Custom DNS servers and mounts over `/etc` or `/etc/resolv.conf` are rejected on these networks. Built-in bridge DNS remains native; existing containers need recreation to acquire managed resolver files. Apps caching nameserver configuration may need a reload after helper replacement. See [DNS lifecycle and limits](SERVICE_DNS.md).
- **Volumes:** no copy-up, drivers other than `local`, driver options, subpaths or mount propagation. Symlink/replaced broker directories and case-only volume name collisions are rejected. Host bind paths must already exist. Named data is not removed by `docker rm -v`; anonymous volumes are.
- **Buildx:** no BuildKit gRPC/session emulation. Use `DOCKER_BUILDKIT=0 docker build`, or `dockair build` for native secret/SSH/multiplatform options. Builds are capped at 512 MiB encoded and expanded context, 100,000 archive entries, and 30 minutes. Links and special archive entries are rejected. The native builder lifecycle remains Apple's responsibility.
- **Registry auth:** Docker login and auth-header forwarding return `501`; native `container registry login` credentials are used. Auth tokens are never persisted in DockAir state.
- **Stats, copy/archive, commit, prune, export/import, Swarm, plugins and Kubernetes:** not part of this gateway.
- **Logs/events:** container attachment and logs use Apple's combined stdout/stderr log; stderr-only attachment/retrieval is rejected. TTY streams carry raw bytes; ordinary streams use Docker frames. No timestamp/since/until/details filtering, historical events or strict Docker log fidelity. `follow` ends when the container stops or the client disconnects. Reconciliation emits `start` for newly discovered owned runs and `die` for their observed exits; it does not recreate every native operation or discover untracked containers. Events describe observation time and are not a durable audit log.
- **Host integration:** no Metal/MLX proxy, FSEvents guest bridge, memory balloon controller, automatic system-wide installation or global Docker socket replacement.

Unsupported meaningful fields return an explicit error before launching a container. Empty Docker default fields are accepted. Unknown routes return `501`; version incompatibility and malformed inputs return `400`; missing resources return `404`; conflicts return `409`; unclassified upstream failures return `500`.

## Local trust boundary

The Unix socket is mode `0600` inside a private directory. Socket access grants the ability to run workloads and mount host files accessible to the daemon's user, like a local Docker socket. Do not expose it over TCP or mount it into untrusted workloads. DockAir calls executables directly, without shell interpolation.

Persistent metadata is written through atomic replacement. A data-directory lock prevents concurrent daemons. Container/volume creation rolls back owned resources on ordinary failures; process crashes at the runtime/metadata boundary may leave a native resource to reconcile manually. The daemon never deletes untracked native containers automatically.

Sandbox deadlines cancel running guest processes. Native preparation RPCs are cooperative and can delay cancellation while an image request completes. Cleanup errors identify the resource requiring attention.

## Primary references

- [Apple Swift API client](https://github.com/apple/container/tree/1.3.1/Sources/Services/ContainerAPIService/Client)
- [Apple Container 1.3.1 command reference](https://github.com/apple/container/blob/1.3.1/docs/command-reference.md)
- [Managed container schema](https://github.com/apple/container/blob/1.3.1/Sources/ContainerResource/Container/ManagedContainer.swift)
- [Container status schema](https://github.com/apple/container/blob/1.3.1/Sources/ContainerResource/Container/ContainerStatus.swift)
- [Image resource schema](https://github.com/apple/container/blob/1.3.1/Sources/ContainerResource/Image/ImageResource.swift)
- [Docker Engine API 1.45](https://docs.docker.com/reference/api/engine/version/v1.45/)

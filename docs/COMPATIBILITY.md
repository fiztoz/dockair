# DockAir 0.2.2 compatibility contract

Target: Apple Container **1.3.x**, Docker Engine API **1.41–1.45**, macOS 26+ on Apple Silicon. The Swift adapter links Apple Container 1.3.1 and checks the running service version through XPC before starting. Newer runtime APIs require verification before changing this guard.

## Supported surface

| Area | Implemented behavior |
| --- | --- |
| Engine | `GET/HEAD /_ping`, `/version`, `/info`; API version negotiation; `/info` image and container counts |
| Containers | Create, list, inspect, start, stop, restart, kill, remove; names and unique ID prefixes; missing native VMs are listed as `dead` |
| Run | `docker run -d`; explicit host port bindings, whole vCPUs, memory, env, command, entrypoint, user, working directory, labels, capabilities, read-only rootfs, DNS options, tmpfs, shared memory and init |
| Logs | Replay/follow and tail; upstream combines stdout and stderr, so stored logs are framed as stdout |
| Exec | Noninteractive commands; concurrent stdout/stderr multiplexing; exit code propagation; in-memory exec inspection |
| Images | List, inspect by reference or ID, pull with live aggregate byte/blob progress, tag, push, remove; native registry credentials |
| Build | Legacy `POST /build`, regular-file tar/gzip contexts, tags, build args, labels, target, platform, pull and no-cache |
| Volumes | Create, list, inspect and remove; host directory broker; anonymous mounts; reference checks and persistence |
| Networks | Bridge list/create/inspect/delete; host-only networks; optional IPv4 subnet; default or one named network per container |
| Events | Live events for operations through this daemon; slow subscribers are disconnected |
| Filters | Array and boolean-set encodings; supported fields validated explicitly |
| Sandbox CLI | Disposable Python workload, network `none`, read-only script directory, CPU/memory/time limits, explicit cleanup |

Only containers created by DockAir are exposed for Docker lifecycle operations. Image storage is shared with the selected Apple Container service. The native default network and DockAir-created networks are visible. Keep each DockAir data directory with the runtime it manages.

## Deliberate limits

- **Foreground run, attach, stdin and TTY:** return `501`. Use detached containers, logs and noninteractive exec.
- **Exit status and wait:** runs started by this daemon are observed with Apple’s Swift `ClientProcess.wait()`, and completed exit codes are persisted. `/wait` supports `not-running` and `next-exit`, including registration before a container starts. If the daemon missed an exit or a container was restarted outside DockAir, inspection reports `ExitCode: -1` with an explanation; wait returns `501` when observation is unavailable. A native VM deleted outside DockAir is inspectable as `dead` until `docker rm`. Kill of a stopped container returns `409`. Exec status is kept in memory until restart or eviction. OOM attribution is not available.
- **Restart policies and health checks:** configured policies and explicit health checks are rejected; inherited image health checks produce a warning and are not scheduled. An unexpected daemon exit does not stop native containers.
- **Compose:** general Compose compatibility is not claimed. Default Compose networks require aliases/service DNS that this adapter rejects. Workloads using explicitly supported network modes and options must be tested individually.
- **Networking:** no host mode, multiple networks, dynamic port allocation, network connect/disconnect, static IPs, aliases or guest `host.docker.internal` synthesis. Published host ports require explicit IPv4 addresses/ports (empty address means `0.0.0.0`). Network inspection lists managed members. Deleting a network that still has managed containers returns `409`. Optional IPAM `Gateway` is accepted and ignored; Apple assigns the gateway from the subnet. `linux/amd64` creates enable Rosetta.
- **Volumes:** no copy-up, drivers other than `local`, driver options, subpaths or mount propagation. Symlink/replaced broker directories and case-only volume name collisions are rejected. Host bind paths must already exist. Named data is not removed by `docker rm -v`; anonymous volumes are.
- **Buildx:** no BuildKit gRPC/session emulation. Use `DOCKER_BUILDKIT=0 docker build`, or `dockair build` for native secret/SSH/multiplatform options. Builds are capped at 512 MiB encoded and expanded context, 100,000 archive entries, and 30 minutes. Links and special archive entries are rejected. The native builder lifecycle remains Apple's responsibility.
- **Registry auth:** Docker login and auth-header forwarding return `501`; native `container registry login` credentials are used. Auth tokens are never persisted in DockAir state.
- **Stats, copy/archive, commit, prune, export/import, Swarm, plugins and Kubernetes:** not part of this gateway.
- **Logs/events:** no timestamp/since/until/details filtering, stderr-only log retrieval, historical events, native events from outside DockAir or strict Docker log fidelity. `follow` ends when the container stops or the client disconnects. Local events are observational, not a durable audit log.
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

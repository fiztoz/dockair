# Implementation architecture

DockAir 0.18 is a Swift package. The CLI uses Swift Argument Parser, the Docker HTTP server uses SwiftNIO, and the runtime adapter links Apple Container 1.3.1 and Containerization 0.42.0. Package.resolved locks the full dependency graph.

```text
Docker CLI / compatible API client
             │ HTTP over private Unix socket
             ▼
SwiftNIO → Gateway actor → validation and Docker translation
                   │              │
                   │          Store / volume broker
                   ▼
        ContainerRuntime protocol
                   │
         NativeRuntime (Swift)
                   │ XPC
        Apple's container-apiserver
                   │
          Linux microVMs / images / networks

POST /build → bounded tar extraction → Swift ProcessRunner
                   │
          Apple's Swift container build → BuildKit
```

## Why Swift

DockAir targets macOS and Apple's container stack. Swift lets it use public native clients and configuration types directly, including ClientProcess.wait for exit observation. It removes the separate Go runtime and the CLI JSON parsing boundary for container lifecycle operations. Classic builds retain Apple's command implementation; Buildx uses a separate native stream proxy for its sessions. The upstream dependency graph includes C/C++ libraries; DockAir's application source and tests are Swift.

## Source map

| Source | Responsibility |
| --- | --- |
| Sources/DockAirCLI/DockAir.swift | Background/foreground daemon, diagnostics, environment, builds and sandbox commands |
| Sources/DockAirCore/HTTP.swift, HTTPConnections.swift | Private Unix sockets, bounded HTTP requests, response streams, connection/task drainage and local client |
| Gateway.swift, Containers.swift | Routing, lifecycle, ownership and exit observation |
| AutoRemove.swift | Reconciled removal after native teardown, anonymous-volume cleanup and persistence retries |
| Runtime.swift | Apple Swift/XPC clients, native configuration, images, networks and exec |
| NativeExitObservation.swift | Native wait submission before start, buffered exit replies and independent observation cancellation |
| Archive.swift | Path metadata, bounded archive staging, validation/repacking and native guest transfer commands |
| StoppedArchive.swift | APFS disk clones, isolated filesystem helpers, initial bundle staging and guarded publication for created/stopped containers |
| Ports.swift | IPv4 TCP/UDP request validation, temporary socket reservations and persisted automatic host-port allocation |
| JSON.swift, Translation.swift | Sendable JSON values, validation and Docker response mapping |
| Store.swift, Volumes.swift | Atomic state, exclusive lock, shared directories, journaled ext4 disks and reference checks |
| Streams.swift | Docker multiplexing, logs, interactive exec sessions and live events |
| ExecOutput.swift | One-frame exec output handoff, acknowledgement after socket delivery and disconnect/cancellation release |
| Attach.swift, Console.swift, ConsoleInput.swift | Pre-start attachment, persistent TTY input, duplex sockets, detach keys and terminal resizing |
| Reconciliation.swift | Startup and periodic native-run discovery, process reconnection and stale-observer protection |
| Supervision.swift, Health.swift | Persisted restart intent, bounded retry scheduling, cancellable guest health probes and bounded health history |
| ServiceDiscovery.swift, ServiceDNS.swift | Network-scoped alias snapshots, CoreDNS helper ownership/recovery and resolver file updates |
| Images.swift, ImageLoad.swift, Networks.swift | Docker image, bounded OCI-layout import, network and volume routes |
| Build.swift, ProcessRunner.swift | Archive validation and bounded native builder invocation |
| DockerBuildKit.swift, BuildKitTransport.swift, BuildKitWire.swift | Docker-driver HTTP/2 sessions, bounded protocol adaptation and acknowledged native image imports |
| BuildKit.swift | Private Buildx remote socket, transparent native BuildKit sessions and connection drainage |
| Sandbox.swift | Native disposable workload, cancellation and independent cleanup |
| Tests/DockAirCoreTests | Swift contract tests and opt-in real Docker/microVM integration |

## Ownership and concurrency

Docker IDs are random 64-character identifiers mapped to native container names. Only owned containers are exposed for Docker lifecycle operations. Image storage is shared with Apple's service. The existing schema-1 metadata format remains readable, including the prototype's null mount arrays.

A Gateway actor owns exec sessions, event subscriptions and exit monitors. A Mutex-backed gate serializes mutations across suspension points so `handle` can `defer` release; actor isolation alone would allow reference-count transactions to interleave. The Store protects value-semantic snapshots with a Swift Mutex. It commits updates through an exclusive temporary file, fsync and atomic rename before publishing the new snapshot.

Long-running response streams release the mutation gate. Build archive extraction runs off the Gateway actor. Log tailing opens the native handle inside the stream so a cancelled client cannot leak it. Pipe reads use Dispatch workers. Exec output serializes stdout/stderr into a one-frame handoff and waits for acknowledgement after the awaited NIO write, so a paused receiver blocks the pipe reader instead of losing protocol bytes. Disconnect releases a pending write; detached terminals continue draining discarded output. Failed startup releases the upgrade before awaiting diagnostic delivery. Each Docker frame is written as one header-and-payload buffer. Slow event subscribers are disconnected when their bounded queue fills.

Pipe reads use POSIX `read` so available bytes are delivered without waiting for a full buffer or process exit. Foundation subprocess termination is registered before launch and buffered in an AsyncStream, preventing missed exits from short commands.

The HTTP server tracks accepted sockets and response tasks independently. Disconnecting a client cancels its task, but a native call may still be suspended; the task stays registered until its response cleanup finishes. Shutdown atomically prevents new registrations, cancels tasks and closes child sockets, closes the listener and gateway streams, then waits for both tracked sets to empty before shutting down the event-loop group. The same drainage applies when server startup fails. Concurrent stop callers await one shared shutdown task. Native operations that ignore cancellation can delay completion; the server keeps its event loops alive until their HTTP cleanup returns.

## Interactive streams

NIO switches from HTTP decoding/encoding to a bounded raw-input stream for exec and attach. Clients requesting Upgrade receive HTTP 101, including forwarding already-received stdin; legacy clients receive an unframed HTTP 200 and must wait for headers before sending raw stdin. Reads follow the stdin consumer; writes await socket completion. EOF on the input half of the socket does not end output delivery. Terminals use raw output; ordinary exec uses Docker stdout/stderr frames.

A per-run ConsoleSession owns stdin and the native process used for resizing. Attach can register before start, so short foreground workloads retain their output and exit status. Container output follows Apple's persistent log, which remains available independently of the attachment and combines stdout/stderr. Each attachment owns a separate log cursor. Exec output uses pipes and a bounded subscription; disconnecting a client detaches its reader while the exec task continues draining. Slow exec readers are disconnected rather than silently losing bytes. Gateway shutdown cancels its exec tasks and disconnects attachments.

Exec creation and start check native container ownership. Start checks again after the HTTP upgrade, holding the mutation gate until native startup completes or fails; cancellation cannot release the gate while startup is still pending. This prevents a delayed upgrade or startup from targeting a newly created container with the same name. Deleting a container invalidates its exec sessions, closes their consoles and drains cancelled exec tasks before allowing name reuse. Capacity cleanup removes completed sessions, not sessions still awaiting their upgrade.

New interactive TTY runs use a mode-0600 named FIFO inside the private `terminals` directory. The native runtime receives a read/write descriptor, whose writer keeps stdin from reaching EOF when the gateway exits. DockAir uses a separate nonblocking writer and saves the FIFO's random identifier with the observed native start. On recovery it reopens only an owned FIFO for the same run; missing files, symlinks, regular files and changed descriptors are refused. Exit/removal unlinks the FIFO, while gateway shutdown preserves it. Ordinary stdin and exec retain anonymous pipes and normal EOF behavior.

Apple's 1.3.1 XPC serializer closes supplied stdio descriptors with POSIX close without invalidating the FileHandle wrappers. The adapter supplies independent descriptor copies with non-closing wrappers for transfer. Original owners can then close safely; this correction also covers sandbox IO. Log descriptors are adopted into owning wrappers so failed HTTP handshakes release them. The store lock uses close-on-exec and explicitly unlocks on destruction, so a child between fork and exec cannot extend the lock's lifetime.

## Exit status

After bootstrap, the adapter submits a native wait synchronously before sending start on the same dedicated XPC connection. Apple's service removes the runtime client during teardown, so waiting only after terminal setup, inspection and metadata persistence can lose a short-lived run's exit. A buffered reply survives those delays and repeated consumption. Exec and sandbox execution use the same observer. Cancelling or dropping observation closes that connection without killing the container. Results carry a run identifier and native start timestamp. The gateway registers its monitor even if inspecting or persisting the new run fails. Waiters also observe an in-memory completion/failure table, so a state-save failure cannot hang `/wait` and an interrupted observation reports an error. Native wait can complete before VM teardown updates the snapshot: a confirmed exit for that exact start takes precedence in Docker inspection, listing and counts.

The completion table retains each container's current run plus historical runs referenced by live wait responses. A response registers before its stream starts; `next-exit` waits registered before a start bind to the first new run even if several runs finish before the stream resumes. Ordinary waits advance across automatic retries. Advancing or releasing a response prunes an unreferenced historical run, including when a client abandons the HTTP handshake. Container removal retires its current-run mapping and marks pending removal waits complete. Runs referenced by existing wait responses remain until those responses finish or are abandoned; unreferenced results are pruned immediately. Removal returns zero for a never-started container and reports an unknown exit explicitly when it cannot be verified. Late callbacks are rejected by the gateway's run guards.

Before opening the Docker socket, and once per second thereafter, the gateway reconciles native snapshots under its mutation gate. It reconnects only persisted containers whose native ownership labels match, and checks the start timestamp again before adopting a run or saving a completion. Recovered runs regain exit observation and resizing; matching persistent TTYs also regain stdin. Newly discovered native starts emit an observational `start` event, and observed completions emit `die`. Old callbacks cannot overwrite a later run. Transient service failures retain metadata and are retried. No historical native event stream is available in the pinned runtime; runs that finish while observation is absent stay explicitly unknown. Missing native VMs remain listed and inspected as `dead` until removed.

## Supervision

Restart intent, attempt count and manual-stop state extend the existing schema with backward-compatible defaults. Exit observation schedules eligible retries only after saving the completion. Reconciliation checks ownership and native start identity, waits for VM teardown, then saves the attempt before starting. Delays double to 60 seconds and reset after a ten-second run. Manual stop/kill cancels pending retries under the mutation gate. Startup evaluates stopped `always` and `unless-stopped` workloads while retaining the distinction from `on-failure`; created and missing native containers are never auto-started.

Each observed run owns one health task. Probes execute outside the gateway mutation gate and capture at most 4096 output bytes. Exec startup has a separate 30-second deadline; the configured probe timeout uses a monotonic deadline measured from the runtime's `started` callback. This follows [Docker's separation of launch and execution budgets](https://github.com/moby/moby/blob/v28.5.2/daemon/health.go#L99-L120). Completion or failure before the callback also ends observation. Both deadlines and external cancellation await exec cleanup before the next probe. Results recheck the native ownership label and start timestamp under the gate before updating health state and emitting a transition event. The latest five results stay in memory. Shutdown cancels probes and releases the gate before awaiting their completion.

Apple's typed OCI image configuration drops Docker extension fields. Image lookup therefore reads the original configuration blob through the public content client, preserving `Healthcheck`, `Shell`, `Volumes` and other Docker metadata. Explicit health fields override inherited values; `NONE` disables execution. Image health probes run with the native container's execution context.

## Automatic removal and cleanup helpers

`AutoRemove` is persisted in the ordinary Docker host configuration and cannot be combined with a restart policy. Reconciliation first observes exits, then considers owned stopped containers with a native start timestamp, or missing native containers left by partial cleanup. It waits for active observers and rechecks ownership/state before deleting. The native API's automatic-removal option remains reserved for internal archive helpers: ordinary workloads stay available long enough for DockAir to retain their logs and exit observations.

Unused anonymous volumes are removed before the container metadata is discarded. The volume broker ignores only the already-deleted container's own reference; other references preserve the shared volume. Keeping the record through cleanup and state persistence lets later reconciliation retry a partial failure. Named volumes remain. If DockAir is offline, cleanup resumes when its state is reopened. `condition=removed` responses register before a possible start and retain the known exit result across metadata removal. New requests for an already-removed container return 404.

Ryuk runs as an ordinary unprivileged container with a published TCP control port and an explicit bind of the selected Docker socket. Apple 1.3.1 detects socket mounts and forwards them into the guest. Ryuk selects resources through the existing label-filtered list routes and removes containers before networks/volumes. Its own `AutoRemove` flag schedules gateway cleanup after it exits. The Node client uses `tail=-1` for log readiness, which now shares the existing all-log path. No timestamp filtering is fabricated. The [native scenarios](TESTCONTAINERS.md) verify normal exit, SIGKILL, unrelated resources and cleanup of a mounted volume.

## Service discovery

Managed networks selected as a workload's primary lazily create a CoreDNS 1.14.7 microVM through the same native Swift adapter. Its configuration is generated from matching network/container ownership and current run state. Creation normalizes up to four managed endpoints, preserves endpoint aliases, and passes the primary attachment first followed by the remaining names in lexical order. All network ownership labels are checked before creating or starting a multi-network workload. Apple 1.3.1 exposes creation-time attachments but no public update operation; connect/disconnect requests return a specific unsupported error.

Reconciliation builds ordinary per-network records and source-address views for verified multi-network clients. A view combines records only from that client's complete, owned native attachment set. Equivalent membership sets share a CoreDNS view; filtered blocks precede the ordinary network block. Conflicting source-address memberships receive no combined view. Duplicate aliases produce all matching addresses. Infrastructure helpers stay outside the Docker container store and survive gateway shutdown. Removing a network deletes only a helper with both matching ownership labels; every configured attachment keeps its network in use.

Each workload's optional `ServiceDNSPath` extends schema 1 with a backward-compatible default. Native creation disables automatic DNS-file generation and mounts that file read-only. Helper restarts can change its IPv4 address, so reconciliation writes new resolver contents without replacing the inode. Atomic replacement invalidates a native single-file virtiofs export. Files use a fixed-length address-plus-comment section, a single bounded write and fsync, with ownership/link checks. CoreDNS configuration is shared as a directory and can be replaced atomically. See [service DNS](SERVICE_DNS.md) for timing, cost and recovery limits.

## Published host ports

`Ports.swift` parses and bounds port requests before resource creation and again after merging image-exposed ports. Automatic bindings and `PublishAllPorts` resolve into ordinary explicit `HostConfig.PortBindings`, so the native adapter, inspection, listing and schema-1 persistence use one mapping. The gateway mutation gate serializes allocation and creation. Stored mappings, all observed native publish descriptors (including ranges), and explicit bindings in the request exclude ports by protocol; this follows Apple's address-independent overlap rule.

Allocation searches 49152–65535 from a random offset, with at most 128 real bind attempts per mapping. TCP probes listen; UDP probes bind without reuse. Close-on-exec descriptors remain owned until native creation and state persistence finish. Exhaustion, cancellation and failed creation release probes; no partial allocation is published to the input config. Created/stopped mappings remain logically reserved by their records. Native snapshots cover other gateways' existing configurations, but this is not a cross-process allocation transaction.

Apple starts forwarding during VM startup and cannot adopt a probe descriptor or update its published-port configuration. Probes must therefore close before startup, and an external process can take a port in that gap or while the VM is stopped. DockAir preserves the selected mapping and reports native startup failure. Recreating the container selects new ports; transparent reallocation would require supported native configuration updates or a separate persistent forwarding service.

## Container archive transfer

`HEAD/GET/PUT /containers/{id}/archive` checks native ownership and selects running-container exec or a stopped-filesystem helper. Apple 1.3.1 exposes copy operations only for running containers and has no public Docker-compatible path-stat endpoint. DockAir uses its existing native exec port to run `/bin/sh` with GNU/BusyBox `stat`, `find` and `tar` as guest root. Paths travel as positional arguments or manifest data, never shell source. The adapter sets the guest working directory and utility search path explicitly. Missing utilities, symlinks and special files receive explicit errors.

Uploads reuse the bounded build tar validator, retaining ordinary permissions and modification times in a private staging directory. Host `tar` repacks only validated members, without ACLs, xattrs or a root directory entry that could change the destination's mode. A preflight checks existing symlink components and requested directory/file type protection before native extraction. Unknown PAX metadata is not forwarded. Staged input is pumped through `ConsoleSession`'s cancellable pipe: Apple's native `FileHandle.readabilityHandler` stream delivers bytes from regular files without an EOF callback, so passing a staged file directly would leave the guest waiting for input. UID/GID preservation is unsupported. Extraction is not a transaction against concurrent guest writes.

Downloads spool guest tar output to a private file with a 512 MiB cap before publishing success. A response owns both its descriptor and workspace, so abandonment before streaming releases the same resources as completion or cancellation. Native work is bounded by a five-minute deadline and remains under the mutation gate until cleanup completes, preventing DockAir from deleting/reusing the target name mid-transfer. Client download backpressure does not retain the mutation gate.

Created/stopped requests use a same-volume APFS clone and a temporary Alpine microVM. The helper runs for at most five minutes with auto-removal, one vCPU, 256 MiB, no networking and a read-only root. Only the cloned target disk is mounted at `/dockair-target`, with `nodev,nosuid,noexec` and read-only access for HEAD/GET. The same transfer scripts operate below this prefix; Docker path-stat headers retain the user's original path. Bind mounts, tmpfs and generated system paths are refused, including uploaded archive entries and recursive parents. Read-only target roots reject uploads. This avoids bootstrapping the target: Apple's bootstrap path truncates logs and cannot reliably clean up an already-stopped snapshot.

Apple creates the filesystem bundle only on first bootstrap. A never-started container initially has only `runtime-configuration.json`; the adapter reads the public `RuntimeConfiguration` format, verifies its ownership/layout and clones its shared image snapshot. After a successful upload and helper shutdown, it stages a complete bundle with `Bundle.create`, corrects embedded paths to their final location, preserves the runtime configuration and atomically exchanges directories. Shared image snapshots are never overwritten. Existing stopped containers instead clone their owned `rootfs.ext4` and atomically replace that disk on success. Descriptor-held identities check device, inode, size, modification and change timestamps; initial bundles also guard the directory and runtime configuration against replacement or added files.

Helper shutdown runs in an independently awaited task, including when preparation, extraction or client cancellation fails. Cleanup failure prevents publication. Commit rechecks native ownership, configuration and start identity, storage identities and cancellation after staging. The mutation gate remains held throughout, preserving target state, logs and exit/restart history. Native state checks and filesystem publication cannot form an atomic transaction against Apple's CLI or other gateways; external mutations of the same container during copying are outside this guarantee. Crash recovery of leftover helpers/staging is not implemented. Started helpers have their own bounded lifetime, and failures identify cleanup problems without publishing uploads.

## BuildKit sessions

`dockair buildkit` runs a separate SwiftNIO listener for Buildx's remote driver. It checks that Apple's `buildkit` container is running and that `/usr/bin/buildctl --addr unix:///run/buildkit/buildkitd.sock debug info` succeeds before opening the private socket. Each accepted connection executes `buildctl dial-stdio` through `ContainerRuntime.execute`, using a non-TTY root process and explicit working directory/address. Stdout is forwarded unchanged; stderr never enters the HTTP/2 byte stream. BuildKit handles its own gRPC, reverse session services, context files, credentials and exporters. No gRPC implementation or protocol translation is added to DockAir.

Reads start from `channelActive`, after registration of the accepted socket. Starting the input task in the child-channel initializer can lose the first manual read when NIO replaces selector interests during registration with `autoRead` disabled. Input uses the existing 32-chunk bounded duplex stream and cancellable console pipe, and output awaits socket writes. Input half-close signals guest EOF while output continues draining. The listener allows 32 concurrent sockets and uses the same independent socket/task tracker as HTTP. Shutdown closes sockets, cancels per-connection execs and awaits their cleanup before stopping the event loops; concurrent stop calls share one task. It never stops the builder VM or deletes its cache.

The Docker HTTP socket implements classic builds and image loading. Remote Buildx can leave results in its cache, write an explicit exporter destination, or send a Docker export to the HTTP image-load route through `--load`/`default-load=true`. The Docker driver uses `/grpc` and `/session` on the ordinary HTTP socket. Socket pairs connect the existing bounded duplex/native-exec transports to SwiftNIO HTTP/2 pipelines; accepted RPCs have independently tracked tasks and channels. The reverse HTTP/2 connection is carried inside BuildKit Control.Session `BytesMessage` frames, with all advertised client services preserved.

A bounded protobuf reader changes only Control.Solve exporter fields and preserves other fields. A single `moby` exporter becomes `docker`; the reverse FileSend transfer is captured only for its registered session and exporter ID. Ordinary context, secret and local-export services are forwarded to the client. Image output reuses the HTTP loader's validation/repacking routine and native import, then reads back the actual stored descriptor before acknowledging FileSend. An independently generated per-build token refuses duplicate transfers and stale import completions. SolveResponse uses the resulting native index digest/descriptor and omits the classic config-ID alias, making `--iidfile` consistent with image inspection. Import failure is a gRPC error and cannot become build success.

The Docker endpoint removes the worker snapshotter label that Buildx uses to infer Docker-engine containerd-store capabilities. The remote endpoint remains transparent. Each gateway permits 32 control/session connections, with leases retained across abandoned handshakes; duplicate reverse-session IDs fail. Inbound RPCs are bounded to 128 per connection. NIO stream backpressure complements the existing bounded raw input queues. Cancellation closes peers and drains request tasks before returning, including native exec startup or imports that ignore cancellation. Sessions do not stop Apple's builder or erase its cache. Native-store base-image resolution and legacy builder-v2 `/build` remain follow-up work. The adapter follows the upstream [Control protobuf](https://github.com/moby/buildkit/blob/v0.28.1/api/services/control/control.proto), [reverse-session framing](https://github.com/moby/buildkit/blob/v0.28.1/session/grpchijack/dial.go), [file exporter acknowledgement](https://github.com/moby/buildkit/blob/v0.28.1/session/filesync/diffcopy.go), and [Buildx Docker driver](https://github.com/docker/buildx/blob/v0.37.1/driver/docker/driver.go). See [BuildKit usage](BUILDKIT.md).

## Image loading

`POST /images/load` accepts the `quiet` option and a tar/gzip OCI layout, including BuildKit's Docker-export format. The HTTP body, expanded archive and repacked tar are each capped at 512 MiB, with 100,000 outer entries. Off-actor validation reuses the build archive parser, rejects unsafe outer member types/paths, and checks bounded regular `oci-layout` and `index.json` controls. The host tar process canonicalizes the validated tree without host metadata before it reaches Apple's archive reader. Image blobs remain opaque; native content ingestion validates their graph and digests.

The response owns its private staging workspace and calls `ContainerRuntime.loadImages` only after streaming starts. `NativeRuntime` uses `ClientImage.load(force: false)` directly over XPC and returns the imported references. Docker-compatible JSON lines carry progress, loaded references or an error; successful imports emit image-load events. Filesystem unpacking is deferred to native container preparation. The mutation gate is released for the response/import, as with pulls. Repacking and import each have a five-minute deadline. Abandoning the response before streaming deletes staging without importing, while cancellation or shutdown during a native call retains staging until that call completes. Imports affect Apple's shared store and may update existing tags; no multi-image transaction or cancellation rollback is promised. Legacy Docker archives without an OCI layout remain unsupported.

## Failure handling

Dockerode's create request repeats query options in its JSON body. Matching string copies of `name`/`platform` are removed before ordinary validation; conflicting copies fail explicitly. Exec start validates its boolean `stdin`/`hijack` client hints while leaving guest attachment fixed by exec creation. Port inspection normalizes empty/omitted `HostIp` to the wildcard address already used by native creation. The pinned Node.js Testcontainers test exercises these boundaries through a real private gateway; its npm dependencies are test-only and do not enter the Swift application.

Runtime errors become Docker JSON errors. Unsupported meaningful options fail before native creation. Container creation records metadata only after the native operation succeeds; ordinary save failures trigger native cleanup before newly allocated volumes are rolled back. A crash between the native and metadata operations can require manual reconciliation. Untracked resources are never deleted automatically.

Build archives are bounded by encoded size, expanded size and entry count. Absolute paths, traversal, links, special files, duplicate files and invalid checksums are rejected before BuildKit runs. POSIX tar and per-entry PAX metadata are supported; global PAX metadata is rejected. The validated Dockerfile is passed as an absolute path.

Sandboxing uses native Swift clients, no network attachment, and a read-only directory containing only the submitted file. Timeout or signal cancellation kills the guest process, and an independent task explicitly deletes the VM. Apple XPC operations are cooperative: pending image preparation may delay cancellation until the service responds. Cleanup failures report the native resource name.

The adapter pins and corrects four upstream 1.3.1 behaviors: the package's vminit default, the omitted `useInit` initializer assignment, string encoding for process-kill signals, and consuming stdio descriptor transfers. These corrections stay at the Swift/XPC boundary; see the [verification record](VERIFICATION.md).

## Build and CI

`make check` runs Swift formatting and tests using the installed full Xcode. It does not change global xcode-select settings. `make build` produces the release binary in bin/dockair. The CI job uses GitHub's [macOS 26 runner](https://github.com/actions/runner-images), which can run the contract suite; native virtualization tests remain an explicit local check.

## Client workflow verification

Version 0.15 accepts the Dev Containers CLI's `Consistency: "cached"` on structured bind mounts. Validation retains ordinary type/source/target/read-only checks and rejects other nonempty consistency values or hints on volumes. The hint remains in HostConfig for inspection; resolved mounts use the existing native VirtioFS path without a separate cache policy. The CLI scenario verifies explicit host/guest reads and writes, not filesystem notifications or a synchronization deadline.

Test-only Node dependencies are pinned separately for [database modules](../examples/testcontainers/package.json) and [Dev Containers](../examples/devcontainers/package.json). `NativeClientWorkflowTests` creates a private gateway and Docker configuration, invokes the real client, checks resource cleanup, and removes its own recorded native resources on failure. The Dev Containers workspace is a disposable copy. Each client checks the selected DockAir endpoint before mutations.

Version 0.17 formats new anonymous volumes and opt-in named `type=ext4` volumes with ContainerizationEXT4. The formatter writes a sparse filesystem with a 4 MiB ordered journal, removes `lost+found` so database initialization sees an empty directory, and synchronizes the file before committing volume metadata. Size validation bounds formatter work and rejects unsupported options before creating resources. Mount resolution validates the backing type, current-user ownership and single link, then rejects any other container reference, including stopped containers and duplicate destinations. The gateway mutation gate keeps reference checks and container creation serialized.

Resolved mounts store an optional `Filesystem` field in the existing schema-1 state. Missing fields remain host shares. NativeRuntime excludes ext4 disks from VirtioFS flags and appends typed block mounts with the requested read-only option, cached I/O and fsync synchronization. The files remain owned by DockAir under its private volume directory, separate from Apple's native volume registry. Existing create rollback, reference protection, removal rollback and anonymous cleanup also cover these disks. No old data is converted or copied up from images. Ext4 reference exclusivity remains until container metadata is removed, preventing two independent VM kernels from consuming one disk. See [storage limits](LINUX_VOLUMES.md).

The PostgreSQL/Redis module scenario now uses default data locations, preserving module readiness and operations without path overrides. Native volume verification checks guest ownership, exact persisted data, gateway restart with a live VM, stopped-reference rejection, recreation and read-only access. Simultaneous sharing remains a host-directory feature.

Version 0.18 adds native Dev Containers Dockerfile/Feature verification and a manual VS Code check using an isolated profile, private Docker wrapper and disposable workspace. The existing Docker-driver Buildx transport handles the CLI-generated Dockerfile stages; no new gateway behavior was needed for the CLI build scenario. The staged IDE helper uses a copied configuration at 2 GiB / one CPU, unique editor challenges and exact host/guest checks tied to the original native start time. That configuration passed terminal execution, repeated saves, window reload and an immediate gateway-reconnection save, then a later save stalled while native exec still worked. The helper now requires a fifth settled-save stage after reconnect; full IDE verification remains incomplete. The 512 MiB control also stalled after gateway restart. No runtime fix is claimed. Feature environment is verified in image configuration and guest exec, with lifecycle metadata retained in `devcontainer.metadata`. Non-root tool execution uses an existing UID 1000 user and does not rewrite workspace ownership. See [DEVCONTAINERS.md](DEVCONTAINERS.md).

The broader 0.18 verification adds official registry-template rendering, a public registry Feature with digest locking, and published-base UID rewrite controls. The native harness cleans uniquely hashed image repositories and generated suffixes. A process-local platform shim exercises the CLI's Linux-host UID branch on macOS; it is a test control and does not change normal CLI behavior. An optional IDE forwarding fixture starts a guest-loopback HTTP service and checks its unique response through the local port observed in Code, without Docker port publication. These helpers add no runtime API support; local-only UID bases and cold large-image build streams retain documented failures.

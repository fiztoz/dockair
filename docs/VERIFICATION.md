# Swift verification record

## 0.2.2: lifecycle honesty and contract mismatches

Verified on 2026-09-09. Strict formatting and **31 default Swift tests** pass (native suites remain opt-in and were not re-run).

Start registers an exit monitor even if `state.json` cannot be written. `/wait` reads an in-memory completion table so a persist failure cannot hang. Store records whose native VM is gone list and inspect as `dead`. `GET /info` reports a real image count. Image `dangling` filters untagged digest names. Push `?tag=` replaces the tag instead of appending it. Kill of a stopped container is `409`. Network delete refuses in-use networks. Invalid container name-filter regex is `400`. `linux/amd64` enables Rosetta. Mutation-gate release is deferred; build extraction and log tailing no longer pin the Gateway actor.

## 0.2.1: terminal-originated runs and pull progress

Verified on 2026-09-08 with Docker 29.8.0 and Apple Container 1.3.1. Strict formatting and **22 default Swift tests** pass; this update adds three regression tests.

Docker includes nonzero `HostConfig.ConsoleSize` metadata when invoked from a terminal, even with `run -d` and `Tty: false`. The old validator rejected those dimensions with `501 terminal sizing`. Earlier Docker integration tests used pipes, which sent zero dimensions and missed this case. The corrected validator accepts well-formed dimensions while still rejecting TTY requests and malformed sizes. A real 32×120 pseudo-terminal run succeeded, native inspection confirmed the container was running, and logs contained `DockAir works`.

Pull progress now forwards aggregate byte and completed-blob counts from Apple's XPC callbacks as Docker `progressDetail` messages. A bounded latest-update buffer and one publisher coalesce frequent callbacks. A regression test holds image pulling open until the HTTP client sees progress, proving that updates reach the client before completion. A fresh `busybox:1.37.0` pull displayed its first progress bar at about 1.8 seconds and continued through 17.33 MB / 52 blobs before completing at about 29.5 seconds. Upstream totals can grow as manifests reveal more content.

The 0.2.1 release was built and the user's gateway restarted on its existing socket. Test containers and the temporary test gateway were removed; the user's Apple Container service remains running.

## 0.2.0 foundation validation

Verified on **2026-09-08** using macOS **26.6.2**, Apple Silicon, Xcode Swift **6.3.3**, Docker CLI **29.8.0**, and Apple Container **1.3.1** (commit `a9a62e2`).

DockAir's CLI, gateway, runtime adapter and tests are Swift. Native lifecycle, image, networking, exec and sandbox operations use XPC. Builds invoke Apple's Swift CLI.

Apple's signed, notarized release package was unpacked into a temporary directory and run with a separate temporary data directory. No global Docker socket or Docker context was replaced.

## Passed

- `make check`: strict Swift formatting plus **19 default tests**. Two additional native suites are opt-in.
- `make build`: optimized arm64 Swift release in `bin/dockair`. The release binary passes background start, status, doctor, environment, stop, Docker exec, native `--init` configuration and the sandbox profile checks.
- Default coverage includes real Docker API negotiation over a private Unix socket, request validation, large integer preservation, concurrent create serialization, metadata persistence/rollback/locking, prototype-state migration, volume ownership, socket file/symlink protection, tar validation and log tailing.
- A missing daemon socket returns an error without an NIO promise leak or crash.
- One hundred short subprocesses finish without losing their termination notification. A separate test verifies live output arrives before process exit and another verifies the subprocess deadline.
- Both native suites pass with `DOCKAIR_TEST_BUILD=1`: real Docker workflows and sandbox cancellation.
- Native Docker checks cover API negotiation, info, image pull/list/inspect, labeled volumes, detached run, CPU/memory settings, inspect, list, logs, stop/start and removal.
- Real exec preserves separate stdout/stderr and exit code **7**.
- Two simultaneous microVMs share one volume. The reader's mount rejects writes; in-use volume deletion is refused.
- Network create/inspect/remove and a published loopback HTTP port returning the expected response body.
- A process exiting **23** is reported correctly by both `docker wait` and container inspection. Docker's pre-start `next-exit` registration succeeds.
- A Dockerfile build, image inspection, default entrypoint/command execution, explicit entrypoint reset, tagging and image removal.
- The sandbox profile verifies a read-only script mount and blocked outbound networking.
- Native sandbox deadline and task cancellation checks complete and remove their VMs. CLI checks return **124** for a two-second execution budget and **130** for SIGINT, followed by an empty sandbox-container listing. The warmed deadline check took about **2.26 seconds**, including cleanup.

The native suites completed in approximately **15.9 seconds** with cached images. These timings describe a particular warmed run, not latency guarantees.

## Runtime compatibility corrections

Apple Container 1.3.1's Swift package needs three adapter-level corrections:

- Supply the matching vminit **0.42.0** default when upstream package consumption produces `vminit:latest`.
- Assign `Flags.Management.useInit` explicitly because its full initializer omits the assignment.
- Encode process-kill signals as strings over XPC. Upstream `ClientProcess.kill` sends an integer, while its server requires a string; without this correction, sandbox cancellation cannot kill the guest.

The latter mismatch was reproduced by a failing deadline check and verified after the correction with real cancellation tests. Sources: [client process implementation](https://github.com/apple/container/blob/1.3.1/Sources/Services/ContainerAPIService/Client/ClientProcess.swift), [server signal decoding](https://github.com/apple/container/blob/1.3.1/Sources/Services/ContainerAPIService/Server/Containers/ContainersService.swift).

## Host networking observation

Earlier runs encountered `No route to host (errno: 65)` in Apple's port-forwarding helper. The same workload failed through Apple's own CLI while direct guest-IP HTTP worked. Later checks succeeded through both the native control and DockAir; System Settings showed Local Network access enabled for `container-runtime-linux`. No DockAir port-mapping change was needed. The precise cause of that transient host/runtime failure was not established.

Published ports rely on Apple's runtime helper and macOS local-network access. See [Apple's local-network privacy implementation](https://github.com/apple/container/blob/1.3.1/Sources/ContainerOS/LocalNetworkPrivacy.swift).

## Verification boundaries

Private-registry credential forwarding, remote pushes, general Compose, Buildx, Testcontainers, Dev Containers, interactive terminals, memory ballooning, filesystem notification forwarding and GPU access were not certified. See [COMPATIBILITY.md](COMPATIBILITY.md) for the implemented contract and [IMPLEMENTATION.md](IMPLEMENTATION.md) for architecture.

## Repeat

```sh
make check
make build
container system start
container image pull python:3.12-alpine
DOCKAIR_TEST_BUILD=1 make test-native
bin/dockair sandbox examples/ai-sandbox/verify_profile.py
```

Native tests remove their own containers and networks. Pulled images and Apple's builder cache remain in the selected runtime. Stop the builder with `container builder stop` when it is no longer needed.

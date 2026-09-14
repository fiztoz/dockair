# Testcontainers on DockAir

DockAir 0.11 supports a verified Node.js Testcontainers slice using explicit host ports and explicit cleanup. The pinned client is **Testcontainers 12.1.0**. This does not certify arbitrary Testcontainers modules, other language clients, Ryuk or Dev Containers.

## Verified workflow

The native test starts `python:3.12-alpine` through `GenericContainer` and verifies:

| Operation | Coverage |
| --- | --- |
| Runtime selection | Private DockAir Unix socket, isolated Docker configuration, selected runtime checked before mutations |
| Create/start | Named `linux/arm64` container, environment, labels, 256 MiB memory and one vCPU |
| Port binding | Explicit host port for container TCP port 8080; inspection reports the binding address |
| Readiness | `Wait.forHttp` validates the exact response body; a separate HTTP request checks the running service |
| Exec | Separate stdout/stderr and exit code 7, with inherited container environment |
| File transfer | `copyContentToContainer` after startup, followed by guest-side content verification |
| Cleanup | `stop({ timeout: 1000, remove: true, removeVolumes: true })`, followed by an empty gateway container store |

The test harness retains native cleanup responsibility if the client fails before returning a started-container handle. It removes only its temporary gateway's recorded workloads. Pulled images remain cached.

## Repeat the verification

Install the test-only client dependencies from the repository root:

```sh
npm ci --prefix examples/testcontainers --ignore-scripts
container system start
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_TESTCONTAINERS=1 \
  make check FILTER='dockerode|inspectedPortBindings|nativeTestcontainersNode'
```

Node.js and Docker CLI with Compose must be on `PATH`; the recorded run uses Node 26.2.0. Testcontainers initializes its Compose client even for this single-container workflow. The Swift native test starts its own private gateway, chooses an available test port, sets the client environment and runs [the scenario](../examples/testcontainers/verify.mjs). No change to the user's default Docker context is needed. Normal `make check` skips this native test and does not require npm dependencies.

## Application setup

For your own tests, select a running DockAir gateway:

```sh
./bin/dockair start
eval "$(./bin/dockair env)"
export TESTCONTAINERS_HOST_OVERRIDE=127.0.0.1
export TESTCONTAINERS_RYUK_DISABLED=true
```

Choose an unused explicit host port with `.withExposedPorts({ container: 8080, host: 18080 })`, use an HTTP readiness strategy, and always stop/remove the returned container in `finally`. A failed `start()` may leave a created workload without a returned handle; arrange owner-scoped cleanup in the test runner, as the native Swift harness does. With Ryuk disabled, process crashes cannot rely on its automatic cleanup. These are Testcontainers' documented [container configuration and cleanup APIs](https://node.testcontainers.org/features/containers/) and [HTTP wait strategy](https://node.testcontainers.org/features/wait-strategies/).

The host override chooses the client's destination. A port binding without `HostIp` listens on `0.0.0.0`, matching the native runtime; it is not restricted to loopback by the override. Fixed ports must not be shared by parallel tests. The native test probes a free port before creation; another host process can still claim it before the native listener binds.

## Remaining limits

- Automatic host-port allocation is unsupported. `.withExposedPorts(8080)` without a host port receives `501`.
- Pre-start and stopped-container file copying are unsupported. Injecting files with `.withCopyContentToContainer(...)` on `GenericContainer` happens before startup; this differs from calling `copyContentToContainer(...)` on a started container.
- Ryuk is disabled for this workflow. Its privileged mode, automatic-removal behavior and access to the Docker socket inside a guest require additional integration.
- Network aliases that Testcontainers attaches after creation require the unsupported network-connect API. No module/network compatibility claim is made by this test.
- Other wait strategies, reuse, restart, custom-image builds, log consumers, other language clients and Dev Containers are not certified by this slice. Existing gateway limits still apply, including rejection of timestamp-filtered log requests.

## Docker client request compatibility

Dockerode sends `name` and `platform` in both the create query and JSON body. DockAir accepts matching string copies, removes them from persisted container configuration and rejects mismatches. Exec start accepts Dockerode's boolean `stdin` and `hijack` transport hints; `AttachStdin` from exec creation still controls guest stdin. Raw exec/attach connections return `101` when the client sends an Upgrade header and `200` otherwise, following [Docker's exec handshake](https://github.com/moby/moby/blob/v26.1.5/api/server/router/container/exec.go). Both forms preserve raw TTY output or Docker stdout/stderr frames. Inspection normalizes omitted/empty binding addresses to the actual native wildcard address, `0.0.0.0`. Unknown meaningful options continue to fail explicitly.

The next Testcontainers milestone is dynamic host-port allocation, followed by pre-start file injection and cleanup-helper support. Docker's default Buildx driver remains separate work: its [build options select the `moby` exporter](https://github.com/docker/buildx/blob/v0.37.1/build/opt.go), so forwarding its transport alone would not supply Docker-engine image-store semantics.

# Testcontainers on DockAir

DockAir 0.17 supports a verified Node.js Testcontainers slice using automatic or explicit host ports, pre-start file injection, explicit cleanup and Ryuk **0.14.0**, plus PostgreSQL and Redis modules with their default data paths on anonymous ext4 volumes. The pinned client and modules are **12.1.0**. A [Go slice](#testcontainers-go) covers testcontainers-go **0.45.0**, a [Java slice](#testcontainers-for-java) covers Testcontainers for Java **2.0.5**, a [Python slice](#testcontainers-for-python) covers Testcontainers for Python **4.15.0**, and a [.NET slice](#testcontainers-for-net) covers Testcontainers for .NET **4.17.0**, all with Ryuk enabled. This does not certify arbitrary module configurations or other language clients. A separate [Dev Containers matrix](DEVCONTAINERS.md) covers an image-based CLI workflow.

## Verified workflow

The native test starts three `python:3.12-alpine` workloads through `GenericContainer`: one with an explicit TCP port, then two concurrent services with automatic TCP/UDP ports. It verifies:

| Operation | Coverage |
| --- | --- |
| Runtime selection | Private DockAir Unix socket, isolated Docker configuration, selected runtime checked before mutations |
| Create/start | Named `linux/arm64` container, environment, labels, 256 MiB memory and one vCPU |
| Port binding | Explicit TCP plus distinct automatic TCP/UDP host ports for concurrent services; inspection reports addresses and assigned ports |
| UDP | Exact datagram echo through each automatically published UDP port |
| Readiness | `Wait.forHttp` validates the exact response body; a separate HTTP request checks the running service |
| Exec | Separate stdout/stderr and exit code 7, with inherited container environment |
| File transfer | `withCopyContentToContainer` before startup; the entrypoint asserts exact content before opening its sockets; `copyContentToContainer` after startup with separate guest-side verification |
| Cleanup | `stop({ timeout: 1000, remove: true, removeVolumes: true })`, followed by an empty gateway container store |

The test harness retains native cleanup responsibility if the client fails before returning a started-container handle. It removes only its temporary gateway's recorded workloads. Pulled images remain cached.

## Ryuk cleanup verification

A separate [Node scenario](../examples/testcontainers/verify-ryuk.mjs) leaves its resources behind and exits normally or kills itself with SIGKILL. The native harness verifies that Ryuk removes two session-labeled containers, a volume mounted by one of them and an unused labeled network, while preserving unrelated container, volume and network controls. DockAir then removes the exited Ryuk container. The test uses a two-second reconnection timeout for speed; Ryuk's pinned default is ten seconds. The primary service matrix above retains its explicit-cleanup control with Ryuk disabled.

Ryuk's selected Docker socket is forwarded into its guest at `/var/run/docker.sock` by Apple Container. No privileged mode is needed; Testcontainers for Java starts it privileged by default, which DockAir maps to every capability inside Ryuk's own VM. Its TCP control port uses the same automatic-port allocation as workloads. The [pinned reaper](https://github.com/testcontainers/moby-ryuk/tree/0.14.0) chooses resources by label and retries failed removals. Keep DockAir running during cleanup: a long gateway outage can exhaust those retries and leave resources. Docker socket access grants the helper the selected gateway's API authority, including shared image operations.

## testcontainers-go

The [Go example](../examples/testcontainers-go) runs testcontainers-go **0.45.0** with its default Ryuk 0.14.0 reaper, against the gateway selected by `DOCKER_HOST`. No `TESTCONTAINERS_*` setting is needed.

| Test | Image | Verified operations |
| --- | --- | --- |
| `TestGenericNginx` | `nginx:1.27-alpine` | Port, HTTP-body and log wait strategies together; environment and labels; a file added before start; host HTTP on the mapped port; exec output and exit code 3; copying a file in and back out after start; copying a directory in; logs and a log consumer; stop and start with the port read again |
| `TestNetworkAliases` | `nginx:1.27-alpine`, `alpine:3.22` | `network.New` with its session labels; a second container reaches the first by network alias |
| `TestDockerfileBuild` | `alpine:3.22` | `FromDockerfile` with a build argument |
| `TestReuse` | `alpine:3.22` | `Reuse: true` returns the same container ID |
| `TestPostgresModule` | `postgres:17-alpine` | Custom database and user, `psql` through exec, snapshot and restore, host connection |
| `TestRedisModule` | `redis:7.4-alpine` | Host `PING` through the connection string |
| `TestMySQLModule` | `mysql:8.4` | Custom database and user, host connection, query through exec |
| `TestMongoModule` | `mongo:7` | Host connection through the connection string, `ping` through `mongosh` |
| `TestKafkaModule` | `confluentinc/confluent-local:7.5.0` | Starter script copied into the started container, topic creation, and a host producer and consumer through the mapped advertised listener |

Five gateway fixes came out of this client. The reaper is named `reaper_` plus a 64-character session ID, which is longer than Apple's container IDs. A port wait execs `/bin/sh` in Ryuk, which has no shell, and needs Moby's exit code 126 to skip that check. Network labels such as `org.testcontainers.sessionId` have uppercase keys, which Apple rejects. Reuse looks containers up with `name=^NAME$`. And the Kafka image has no `tar`, so uploads fall back to one exec per entry. See [VERIFICATION.md](VERIFICATION.md).

Repeat it with:

```sh
container system start
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_TESTCONTAINERS=1 \
  make test FILTER=nativeTestcontainersGo
```

Go 1.26 or later must be on `PATH`, and the first run downloads the pinned modules and about 2.5 GB of images. The Swift test starts a private gateway, runs `go test ./...` in the example with `-mod=readonly`, and then waits for Ryuk to remove every container and network the session created, itself included. To use your own gateway instead, run `go test ./...` in the example directory after `eval "$(./bin/dockair env)"`.

## Testcontainers for Java

The [Java example](../examples/testcontainers-java) runs Testcontainers for Java **2.0.5** (docker-java 3.7.1, JUnit 6.1.3) with its defaults, including Ryuk started privileged, against the gateway selected by `DOCKER_HOST`. Only `TESTCONTAINERS_REUSE_ENABLE=true` is set, for the reuse test.

| Test | Image | Verified operations |
| --- | --- | --- |
| `GenericTest.nginxLifecycle` | `nginx:1.27-alpine` | Listening-port (external and internal check), HTTP-body and log waits together; environment and labels; `withCopyToContainer` before start; host HTTP; exec stdout, stderr and exit code 3; copying a file and a directory in after start and a file back out; logs and a log consumer |
| `GenericTest.networkAliases` | `nginx:1.27-alpine`, `alpine:3.22` | `Network.newNetwork()` and `withNetworkAliases` |
| `GenericTest.dockerfileBuild` | `alpine:3.22` | `ImageFromDockerfile` with a build argument |
| `GenericTest.reuse` | `alpine:3.22` | `withReuse(true)` returns the same container ID |
| `ModulesTest.postgresJdbc` | `postgres:17-alpine` | `@Testcontainers`/`@Container` lifecycle and a JDBC query |
| `ModulesTest.jdbcUrlContainer` | `postgres:17-alpine` | A `jdbc:tc:postgresql:17-alpine:///app` URL |
| `ModulesTest.mysqlJdbc` | `mysql:8.4` | JDBC query |
| `ModulesTest.mongo` | `mongo:7` | Driver `ping` |
| `ModulesTest.redis` | `redis:7.4-alpine` | Jedis `SET`/`GET` on the mapped port |
| `ModulesTest.apacheKafka` | `apache/kafka:3.9.1` | `KafkaContainer`; produce and consume from the host |
| `ModulesTest.confluentKafka` | `confluentinc/cp-kafka:7.9.2` | `ConfluentKafkaContainer`; produce and consume from the host |

Five gateway fixes came out of this client:
- `/info` ServerVersion must be a Docker release of at least 1.6.0, so DockAir reports Docker Engine 26.1.0.
- Every pull must end with Moby's `Downloaded newer image` or `Image is up to date`.
- A classic build's image ID is read only from `Successfully built`.
- Exec create bodies repeat the container as `containerId`.
- Ryuk is privileged by default; DockAir now gives a privileged container every capability inside its own VM.

See [VERIFICATION.md](VERIFICATION.md).

Repeat it with Java 21 or later on `PATH`:

```sh
container system start
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_TESTCONTAINERS=1 \
  make test FILTER=nativeTestcontainersJava
```

The example's `mvnw` downloads Maven 3.9.16 (checked against its SHA-256) and the pinned dependencies on first use, and the images total about 3 GB. The Swift test starts a private gateway, runs `mvnw test`, and waits for Ryuk to remove every container and network the session created. To use your own gateway instead, run `./mvnw test` in the example directory after `eval "$(./bin/dockair env)"` and `export TESTCONTAINERS_REUSE_ENABLE=true`.

## Testcontainers for Python

The [Python example](../examples/testcontainers-python) runs Testcontainers for Python **4.15.0** on the Docker SDK for Python (docker-py) **7.2.0** with its defaults, including the Ryuk **0.8.1** reaper it pins, against the gateway selected by `DOCKER_HOST`. No `TESTCONTAINERS_*` setting is needed.

| Test | Image | Verified operations |
| --- | --- | --- |
| `test_nginx_lifecycle` | `nginx:1.27-alpine` | Port, HTTP-body and log waits together; environment and labels; `with_copy_into_container` before start; host HTTP; exec exit code 3 with both streams' text; copying bytes (mode `600`) and a directory in after start and a file back out; logs; parsed inspect data; stop and start with the port read again |
| `test_exit_code_and_streams` | `alpine:3.22` | `wait()` returns exit code 7; both output lines are in the logs |
| `test_mounts` | `alpine:3.22` | `with_volume_mapping` (a writable bind mount) and `with_tmpfs_mount` |
| `test_network_aliases` | `nginx:1.27-alpine`, `alpine:3.22` | `Network()` with `with_network_aliases`; a second container reaches the first by alias |
| `test_dockerfile_build` | `alpine:3.22` | `DockerImage` with a build argument (docker-py's classic build); the image is run, then removed |
| `test_ryuk_reaps_a_killed_session` | `alpine:3.22` | A child session with a container and a network kills itself with SIGKILL; Ryuk removes both, then itself |
| `test_postgres` | `postgres:17-alpine` | The module's `psql` readiness exec; a SQLAlchemy query through pg8000 |
| `test_mysql` | `mysql:8.4` | Log readiness; a SQLAlchemy query through PyMySQL |
| `test_mongodb` | `mongo:7` | Log readiness; PyMongo `ping` |
| `test_redis` | `redis:7.4-alpine` | Ping readiness; `SET`/`GET` on the mapped port |
| `test_kafka` | `confluentinc/cp-kafka:7.9.2` | KRaft mode; the start script copied into the started container; kafka-python produces and consumes from the host |
| `test_missing_image_raises_image_not_found` | none | `images.get` and `containers.create` raise `ImageNotFound` |
| `test_foreground_run_returns_only_the_output` | `alpine:3.22` | `containers.run(…, remove=True)` returns the output alone; a failing run raises `ContainerError` |
| `test_decoded_pull_progress` | `alpine:3.22` | `api.pull(stream=True, decode=True)` ends with Moby's status line |
| `test_live_events_and_stats` | `alpine:3.22` | `events(decode=True)` delivers `start` as it happens; `stats(decode=True)` delivers a sample |
| `test_top_returns_guest_pids_without_the_inspection_process` | `alpine:3.22` | Default and custom-column `Container.top()` return only the workload (`PID=1`, `sleep 300`); stopped-container top returns `409`; 256 MiB/one vCPU with no networking |
| `test_diff_compares_the_original_image_and_excludes_mounts` | `alpine:3.22` plus cached `python:3.12-alpine` inspector | Never-started, running and cleanly stopped `Container.diff()`; added/changed/deleted paths, nested parents, FIFO/hardlink/symlink metadata, no symlink traversal, and exclusion of an owned bind mount; target 256 MiB/one vCPU with no networking |

The example runs **17 pytest tests**. The last six call the SDK directly, as code that uses `get_docker_client()` or `get_wrapped_container()` does.

Seven gateway fixes came out of this client:
- A missing image returns Moby's `No such image`, which is how docker-py knows to pull.
- Boolean query values are read as Moby reads them; docker-py sends `True` and `False`.
- Tar archives may name entries with a leading `/` and end without end-of-archive blocks, as Python's tarfile writes them.
- A stderr-only log request returns nothing instead of `501`; the client reads each stream with its own request.
- Exec create bodies repeat the container as `Container`.
- A followed log ends quietly when its container is removed.
- Streamed responses are chunked, which docker-py needs to read them piece by piece.

See [VERIFICATION.md](VERIFICATION.md).

**Process tables:** `top()` uses the image's own `ps`, requires `/bin/sh` and `ps`, and reports guest-namespace PIDs/columns rather than Docker's host PIDs. The inspection process is excluded. Custom `ps_args` is whitespace-separated argv, not shell syntax, and must retain one unmodified `PID` header; header remapping/equals-form options are unsupported. `diff()` compares read-only cloned snapshots against the native container's original image descriptor, not its mutable tag or a tar export. It uses Moby-style metadata changes, not payload hashes, and excludes mount contents. See [the exact limits](COMPATIBILITY.md#deliberate-limits).

**Filesystem changes prerequisite:** prepare the cached, unpacked ARM64 inspector explicitly before running the example: `container image pull --platform linux/arm64 docker.io/library/python:3.12-alpine` (downloads from the registry). Original image and configured guest-init snapshots must remain cached. Running snapshots briefly freeze/thaw the guest filesystem; dirty/recovery-required snapshots are refused rather than repaired. Inspectors use 512 MiB and no networking. The 180-second cancellation deadline is cooperative across native RPCs. See [the complete diff contract](COMPATIBILITY.md#filesystem-changes).

**Logs:** DockAir reports Apple's single log as stdout. `get_logs()` therefore returns everything in its first element and `b""` in its second. Log waits work, because they search both; `predicate_streams_and=True` cannot match.

Repeat it with [uv](https://docs.astral.sh/uv/) on `PATH`:

```sh
container system start
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_TESTCONTAINERS=1 \
  make test FILTER=nativeTestcontainersPython
```

uv builds the example's `.venv` from `uv.lock` on first use, with Python 3.11 or later, and the first run downloads about 1.3 GB of images. The Swift test starts a private gateway, runs `uv run --locked pytest`, and checks that the session left no container, network or volume. To use your own gateway instead, run `uv run --locked pytest` in the example directory after `eval "$(./bin/dockair env)"`.

## Testcontainers for .NET

The [.NET example](../examples/testcontainers-dotnet) runs Testcontainers for .NET **4.17.0** (Docker.DotNet.Enhanced **4.3.3**, Npgsql **10.0.0**) against the gateway selected by `DOCKER_HOST`, with default privileged Ryuk **0.14.0**. NuGet dependencies and their hashes are locked in `packages.lock.json`; no `TESTCONTAINERS_*` setting is needed.

| Scenario | Image | Verified operations |
| --- | --- | --- |
| Generic lifecycle | `nginx:1.27-alpine` | Internal-port, HTTP and log waits; automatic host port; environment, labels, 256 MiB/one-vCPU limits; pre-start byte injection; exact host HTTP body; separate exec stdout/stderr and exit code 3; post-start file round-trip and mode `600`; logs; stop/start with the mapped port read again |
| Network aliases | `nginx:1.27-alpine`, `alpine:3.22` | `NetworkBuilder`, `WithNetwork` and `WithNetworkAliases`; a second guest reaches nginx by alias |
| One-shot exit | `alpine:3.22` | `WaitStrategyMode.OneShot`, `GetExitCodeAsync` returns 7, both output lines in the logs |
| PostgreSQL module | `postgres:17-alpine` | Custom database/user; module readiness; Npgsql query through `GetConnectionString()` |
| Redis module | `redis:7.4-alpine` | Module readiness; host RESP PING on the mapped port |
| Ryuk-owned resources | `alpine:3.22` | A deliberately undisposed container, network and mounted volume; after process exit the Swift harness verifies their removal, Ryuk's removal, and the exact pre-test native container identities |

Three gateway fixes came out of this client:
- Docker.DotNet.Enhanced repeats the create query's `name`/`platform` as PascalCase `Name`/`Platform` in JSON. Matching echoes are accepted and stripped; malformed or conflicting copies return `400`.
- .NET's log waits send a nonnegative numeric `since` at or before container creation. That boundary cannot exclude any guest output and is accepted as a no-op. Later boundaries remain unsupported; Apple supplies no per-line timestamps.
- Exec inspection now returns typed `false`/empty-string defaults instead of `null` when exec creation omitted optional fields; the .NET decoder requires the boolean types.

**Logs:** explicit `GetLogsAsync` calls use `timestampsEnabled: false`. Apple supplies a single combined log, reported as stdout; timestamped logs, arbitrary `since`/`until` filtering and strict stream fidelity are not supported. The example does not verify .NET Dockerfile builds, reuse, other modules or the .NET client's SIGKILL cleanup. See [VERIFICATION.md](VERIFICATION.md).

Repeat it with the **.NET 10 SDK** on `PATH` and Apple Container already started:

```sh
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_TESTCONTAINERS=1 \
  make test FILTER=nativeTestcontainersDotNet
```

The Swift harness starts a private gateway, strips inherited Docker/Testcontainers settings, isolates HOME and Docker configuration, and runs `dotnet run -p:RestoreLockedMode=true`. The first run restores NuGet dependencies and pulls missing images; these caches remain afterward. The program checks that its selected runtime is DockAir before mutations, and the harness checks all six success markers and resource cleanup. To run against your own gateway, follow the [example README](../examples/testcontainers-dotnet/README.md).

## Database module recipes

The [module scenario](../examples/testcontainers/verify-modules.mjs) starts PostgreSQL and Redis concurrently with Ryuk enabled and automatic host ports. Dependencies are pinned to `@testcontainers/postgresql` / `@testcontainers/redis` **12.1.0**, `pg` **8.23.0** and `redis` **6.2.1**.

| Module and image | Required configuration | Verified operations |
| --- | --- | --- |
| PostgreSQL, `postgres:17.6-alpine` | Default data directory on anonymous ext4 storage | Default health/listening-port readiness, custom database/user/password, host SQL create/insert/select, module snapshot/restore through guest exec |
| Redis, `redis:7.4.5-alpine` | Default working directory `/data` on anonymous ext4 storage | Default log readiness, password authentication, host PING/SET/GET/DEL |

Both use 512 MiB and one vCPU. Their image-declared anonymous volumes now use Linux ext4 backing, so the default entrypoints can change ownership and permissions. The client scenario applies no `PGDATA` or working-directory override:

```js
const postgres = await new PostgreSqlContainer("postgres:17.6-alpine").start();
const redis = await new RedisContainer("redis:7.4.5-alpine").start();
```

These anonymous disks are removed during cleanup. For retained database data, create a named volume with `docker volume create --opt type=ext4 --opt size=4G NAME` and mount it at the image's data directory. An ext4 volume permits one container reference, including stopped containers; remove the old container before attaching its volume to a replacement. See [Linux volume backing and limits](LINUX_VOLUMES.md).

Existing host-backed anonymous volumes and ordinary named host-directory shares retain their earlier ownership restrictions. Recreate old disposable test containers to acquire ext4 storage; migration is not automatic. PostgreSQL TLS and Redis persistence/import are unverified by the module scenario. The module APIs are documented upstream for [PostgreSQL](https://node.testcontainers.org/modules/postgresql/) and [Redis](https://node.testcontainers.org/modules/redis/).

## Repeat the verification

Install the test-only client dependencies from the repository root:

```sh
npm ci --prefix examples/testcontainers --ignore-scripts
container system start
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_TESTCONTAINERS=1 \
  make check FILTER='nativeDockerLinuxVolumes|nativeTestcontainersModules|nativeTestcontainersRyuk|nativeDockerAutomaticRemoval|nativeTestcontainersNode'
```

Node.js and Docker CLI with Compose must be on `PATH`; the recorded run uses Node 26.2.0. Testcontainers initializes its Compose client even for these GenericContainer workflows. The Swift native test starts its own private gateway, chooses an available port for the explicit-port control, sets the client environment and runs [the scenario](../examples/testcontainers/verify.mjs). No change to the user's default Docker context is needed. Normal `make check` skips this native test and does not require npm dependencies.

## Application setup

For your own tests, select a running DockAir gateway:

```sh
./bin/dockair start
eval "$(./bin/dockair env)"
export TESTCONTAINERS_HOST_OVERRIDE=127.0.0.1
unset TESTCONTAINERS_RYUK_DISABLED
```

Use `.withExposedPorts(8080)` for an automatic TCP port, or `.withExposedPorts("8081/udp")` for UDP. Read the assigned host port with `getMappedPort(8080)` / `getMappedPort("8081/udp")`. HTTP and log-message readiness have native coverage. Stop/remove returned containers in `finally` when practical; Ryuk handles resources left after the client connection closes, including a client crash. A failed `start()` can leave a created workload without a returned handle. If Ryuk is disabled, the test runner must own that cleanup, as the explicit-cleanup Swift harness does. These are Testcontainers' documented [container configuration and cleanup APIs](https://node.testcontainers.org/features/containers/) and [HTTP wait strategy](https://node.testcontainers.org/features/wait-strategies/).

The host override chooses the client's destination. A port binding without `HostIp` listens on `0.0.0.0`, matching the native runtime; it is not restricted to loopback by the override. Automatic mappings are selected and persisted during creation and stay stable across container and gateway restarts. Real socket probes and existing configurations avoid known conflicts, but Apple binds its listeners later at startup. A competing host process can still claim a selected port, including while a VM is stopped; startup reports the native error. Free that port or recreate the container for a fresh allocation. Explicit fixed ports remain supported and must not be shared by parallel tests. See [allocation limits](COMPATIBILITY.md).

## Remaining limits

- `.withCopyContentToContainer([{ content: "ready", target: "/tmp/proof" }])` is verified before startup. Created/stopped copies require same-volume APFS cloning and boot a temporary 256 MiB Alpine helper for each archive request. Copies cover the root filesystem; mounted volumes, tmpfs and generated system paths remain unsupported. Read-only root filesystems reject uploads. See [archive limits](COMPATIBILITY.md).
- Privileged Ryuk gets every capability inside its own VM, as any `--privileged` container does. Custom Ryuk images and cleanup of labeled built images are not certified. Automatic removal is gateway-managed and resumes after gateway restart; Ryuk itself needs the gateway available to clean up other resources.
- Network aliases that Testcontainers attaches after creation require the unsupported network-connect API. The verified database recipes use the default network and mapped host ports; module network attachment remains unverified.
- Wait strategies beyond the verified HTTP/log-message and PostgreSQL health/listening-port paths, container reuse/restart, custom-image builds, log consumers and other language clients are not certified by this slice. Existing gateway limits still apply, including rejection of timestamp-filtered log requests.

## Docker client request compatibility

Dockerode sends `name` and `platform` in both the create query and JSON body. DockAir accepts matching string copies, removes them from persisted container configuration and rejects mismatches. Exec start accepts Dockerode's boolean `stdin` and `hijack` transport hints; `AttachStdin` from exec creation still controls guest stdin. Raw exec/attach connections return `101` when the client sends an Upgrade header and `200` otherwise, following [Docker's exec handshake](https://github.com/moby/moby/blob/v26.1.5/api/server/router/container/exec.go). Both forms preserve raw TTY output or Docker stdout/stderr frames. Inspection normalizes omitted/empty binding addresses to the actual native wildcard address, `0.0.0.0`. Unknown meaningful options continue to fail explicitly.

Further module coverage needs workload-specific verification and post-create network attachment; Dev Containers builds and Features remain open. The [Docker-driver Buildx slice](BUILDKIT.md) is available in 0.16; this does not certify Testcontainers Dockerfile builds or legacy builder-v2 REST clients.

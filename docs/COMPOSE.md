# Compose verification matrix

Verified on 2026-09-11 with DockAir **0.7.0**, Docker CLI **29.8.0**, Compose **5.5.1** and Apple Container **1.3.1** (this manual matrix was not re-run on 1.6.0 or 1.7.1; the native Compose tests passed on both). DockAir targets a defined Compose subset. The example at [examples/compose-dockair](../examples/compose-dockair/README.md) has two Alpine services, a shared named volume and a health dependency. Both services use `network_mode: none`; their communication is through files.

## Tested lifecycle

The opt-in `nativeSupervisionAndCompose` test uses the actual Docker CLI and Compose plugin against a private DockAir socket and the active Apple Container service. Each run uses unique project/container/image names and removes its test resources.

| Workflow | Coverage |
| --- | --- |
| `compose up -d --wait` | Creates a named volume and both services; starts the reader after the worker becomes healthy |
| `depends_on: condition: service_healthy` | Receives valid Docker health status and timestamped probe history |
| `compose ps --format json` | Reports running services and health |
| `compose exec -T` | Reads the writer's file through the reader's read-only volume attachment |
| Repeated `compose up -d --wait` | Keeps the existing container IDs |
| `compose stop`, then `compose start --wait` | Stops and starts existing containers with renewed health observation |
| `compose down -v` | Removes both containers and the shared volume |
| Resource settings | Whole vCPUs and explicit memory limits |
| Restart policy | Example accepts `unless-stopped`; separate native coverage exercises `on-failure:2` through the final exit |

## Service DNS matrix

The additional [compose-dns example](../examples/compose-dns/README.md) uses a default Compose network, a Python HTTP service and an Alpine reader. `nativeServiceDNSAndCompose` verifies:

| Workflow | Coverage |
| --- | --- |
| `compose up -d --wait` | Creates the default network and a managed DNS helper; reader health reaches the server by service name |
| Explicit alias | HTTP requests to `api.internal` reach the same server |
| Repeated `up` | Preserves workload IDs |
| Shared alias | A lookup returns both live IPv4 addresses |
| Network scope | The same `web` alias resolves to different services on two networks; an alias present only on the other network returns NXDOMAIN |
| Stop, restart and removal | Records disappear and return as native addresses change |
| Helper restart | Running guests receive the helper's new IPv4 address through their read-only resolver files |
| Gateway restart | Keeps the existing helper run and resumes publication |
| Forced recreation after recovery | Creates new workload IDs under the original Compose names and restores alias-based HTTP |
| DNS transport | UDP, TCP, empty successful AAAA replies for local names, and upstream resolution of `example.com` |
| `compose stop/start`, `down` | Restores healthy services, then removes workloads, networks and helpers |

Each managed network selected as a workload's primary adds a 256 MiB, one-vCPU DNS VM. Record updates take a few seconds. See [service DNS](SERVICE_DNS.md) for old-container migration, offline behavior and resolver limitations.

## Multiple-network matrix

The [compose-multinet example](../examples/compose-multinet/README.md) has a frontend HTTP service, a backend HTTP service and a client attached to both networks. `nativeMultipleNetworksAndCompose` verifies:

| Workflow | Coverage |
| --- | --- |
| `compose up -d --wait` | Client health reaches both services through their endpoint aliases |
| Container inspection | Reports both native attachments with their network IDs and IPv4 addresses |
| DNS membership | The dual-network client resolves both services; each single-network service receives NXDOMAIN for the other service's alias |
| Shared alias | The dual-network client receives both addresses; a single-network caller receives only its own network's address |
| Repeated `up` | Keeps the same workload IDs |
| Gateway and DNS helper restart | Retains the existing helper on gateway restart, then recovers both service lookups after stopping that helper |
| `compose stop/start`, `down` | Returns to healthy service, then removes workloads, resolver files, networks and helpers |
| Network changes | `connect` and `disconnect` fail explicitly without changing attachments; removing an attached network fails as in use |
| Attachment boundary | A separate workload starts with four distinct native interfaces; five endpoints fail before creating workload or helper resources |

All attachments must be selected at container creation. Apple Container 1.7.1 has no public attachment-update operation, so a changed network list requires recreation. DNS visibility follows verified memberships; it does not enforce network traffic isolation.

## Application development matrix

The [Compose development example](../examples/compose-development/README.md) exercises a Dockerfile-built Python HTTP app and PostgreSQL with an ext4 database volume through DockAir 0.19.0. Its `nativeComposeDevelopment` regression runs the dependency-free Node verifier against a private gateway and unique project.

| Workflow | Coverage |
| --- | --- |
| `up -d --build --wait` | Docker-driver Buildx builds the app; database and app become healthy |
| Service DNS and writes | App connects to `db`, reads a counter and commits an increment |
| Automatic loopback port | Host HTTP requests use the address returned by `compose port` |
| Host source edit | Changed `message.txt` is visible in the app through its bind mount |
| App force recreation | App receives a new container ID and retains the database counter |
| `down`, then `up --wait` | Database receives a new container ID while retaining its data on the named ext4 volume |
| Cleanup | `down --volumes --rmi local` removes the unique project, data volume and app image |

## Web app + PostgreSQL + Redis stack

The [compose-stack example](../examples/compose-stack/README.md) is build-free: `python:3.12-alpine`, `postgres:17.6-alpine` and `redis:7.4.5-alpine`, all with `pull_policy: never`, on one project network with ext4 volumes for both stores. The app's runtime is a read-only bind mount; its code and SQL migrations arrive only through Compose Watch `sync`, and a small inotify dev server reloads the worker and applies new migrations. `nativeComposeStack` runs the dependency-free Node verifier against a private gateway and unique project, and is case 14 of the [Phase 2 profile](PHASE2.md).

| Workflow | Coverage |
| --- | --- |
| `up -d --wait` | PostgreSQL and Redis become healthy first; the app is healthy only once it reaches both by service name |
| Initial `watch` sync | Code and the first migration arrive without a container restart; the dev server applies the migration and loads the code |
| Writes | Notes stored in PostgreSQL; Redis counts them and caches the list per code version |
| Code edit | New worker process and generation; same container ID, `StartedAt` and dev-server boot |
| New migration | Applied once by the dev server in the same container; earlier `applied_at` values unchanged |
| `restart app` | New container start; synced code kept; no migration applied again |
| Gateway replacement | Container IDs, worker pid, Watch process, service DNS writes and later code reloads survive |
| `down`, then `up --wait` | Three new containers; notes, migration history and the Redis append-only counter persist on the named ext4 volumes |
| `down --volumes` | No project containers or volumes remain; the native inventory is unchanged |

Compose 5.7.0's `initial_sync` copies files without restarting the service, even for a `sync+restart` rule, so this stack does not rely on `sync+restart` to apply its first migrations.

## Opt-in Compose Watch rebuild

The separate [compose-rebuild fixture](../examples/compose-rebuild/README.md) passed natively on Apple Container **1.7.1**, Docker **29.9.3**, Compose **5.7.1**, Buildx **0.39.0** and Bun **1.4.4**. It uses a private gateway, cached Python/PostgreSQL/Redis images, whole-vCPU limits and two ext4 data volumes. The app serves a file copied into its image, not a bind mount; PostgreSQL/Redis are seeded and queried through `compose exec`, not through the app.

| Workflow | Coverage |
| --- | --- |
| Initial Docker-driver build and `up --no-build --pull never --wait` | Cached base, no workload image pulls, all services healthy |
| `watch --no-up` and one build-input edit | Waits for Watch readiness; image rebuild replaces the app and serves new baked HTTP content on its re-resolved published port |
| Dependency isolation | PostgreSQL/Redis container IDs, `StartedAt` and seeded values remain unchanged |
| Cleanup | Watch stops before ownership-checked teardown; exact test image untagging disables GC; full SDK inventory restored |

This case requires explicit `DOCKAIR_TEST_BUILD=1` and `DOCKAIR_TEST_COMPOSE_REBUILD=1` opt-ins and an already-running builder. It **writes shared BuildKit cache** and is deliberately not added to the build-free Phase 2 profile. Short generated project names leave room for Compose's temporary recreation name within the 63-character limit. See the [verification record](VERIFICATION.md) for failures found during fixture development, cleanup evidence and limits.

## Real-world stacks (2026-11-16)

Seven official self-hosting compose files were run unchanged, apart from generated secrets, a localhost port override for Plausible and Paperless's required `PAPERLESS_SECRET_KEY`. Each ran with `docker compose up -d --wait`, an HTTP probe of the app, then `down -v`.

| Stack | Result | Notes |
| --- | --- | --- |
| Immich v3.4.1 (server, machine learning, Valkey, Postgres) | Passes, API `200` | Postgres data on a bind mount uses an ext4 disk in the folder |
| Paperless-ngx at 4610171 (Postgres, Valkey, Gotenberg, Tika) | Passes, `302` to login | Valkey's volume at its `WORKDIR` uses ext4 |
| Mattermost at 12bbeda (without nginx) | Passes, ping `200` | `no-new-privileges` accepted with a warning; app folders get the image's owner |
| Supabase at e709326 (11 services) | Passes, all healthy | `:Z` binds; the database bind found through `PGDATA` |
| Plausible CE at ec6c4da | Fails | ClickHouse `chown`s its log volume `/var/log/clickhouse-server`, which is neither a `VOLUME` nor the `WORKDIR`, so it is a VirtioFS share. Workaround: `driver_opts: {type: ext4}` on `event-logs` |
| Authentik 2026.8.5 | Fails | The worker `chown`s its bind folders `./data` and `./certs`. VirtioFS refuses `chown` on a share's root; there is no `VOLUME` signal |
| n8n at 1f1d745 | Fails before start | Apple's registry client refuses `docker.n8n.io`, whose token service is `auth.docker.io` on another domain. Use `n8nio/n8n` from Docker Hub |

On a VirtioFS share (a bind mount or a host-directory volume), `chown` and `chmod` on the share's root return `EPERM`. Inside it, `chmod` works, `chown` succeeds without effect, and files show as `0:0`. One Paperless run failed `db` name resolution for its whole wait after earlier stacks had come and gone; it passed on every later run, including alone, and is not reproduced.

## Outside this matrix

Dynamic network connect/disconnect, gateway priorities, Swarm deployment options and arbitrary existing Compose stacks remain outside this matrix. `docker update` has the bounded contract described in [compatibility](COMPATIBILITY.md). Additional Buildx operations have their own [build matrix](BUILDKIT.md). The Opossum example is a separate native integration.

## Compose Watch and the Phase 2 baseline

The [build-free Watch example](../examples/compose-watch/README.md) is now a verified workflow: initial sync, edits, create/delete/rename, atomic editor saves, ignored paths, nested transfers, and `sync+restart` while running as `1000:1000`. A flat Linux inotify watcher updates an in-memory content snapshot; HTTP requests do not reread host files. Nested transfers are checked through guest reads, not claimed as recursive inotify coverage. The same Watch process also survives private gateway replacement and delivers subsequent edits.

Compose 5.7.0 sends archive uploads with `copyUIDGID=true`; DockAir now supports that path with sanitized numeric owner metadata. Existing destination parents keep their metadata. Implicit new parents can be root-owned, so the example creates its initial writable nested target as the service user. This does not add a host FSEvents/vsock agent or certify every framework's watcher.

Run `make test-phase2` for the [sequential single-gateway acceptance profile](PHASE2.md), or `DOCKAIR_TEST_COMPOSE_WATCH=1 make test-native FILTER=nativeComposeWatch` for just Watch. The profile requires cached images and an already-running runtime; it does not start the shared builder or run pruning. Concurrent independent native clients remain a documented failing boundary, not a fixed concurrency guarantee.

The 0.6.2 verification also exercises this matrix alongside the optional four-gateway stress workload, retaining the examples' original health settings. Exec startup now has a separate budget, and the terminal harness retries notifications during Docker's initial resize. See the [timing verification record](VERIFICATION.md#062-health-timeouts-and-terminal-timing).

## Reproduce

```sh
make check DOCKAIR_TEST_RUNTIME=/usr/local/bin/container

# Focused DNS and Compose verification:
make check FILTER=nativeServiceDNS DOCKAIR_TEST_RUNTIME=/usr/local/bin/container

# Multiple attachments, scoped DNS and Compose recovery:
make check FILTER=nativeMultipleNetworks DOCKAIR_TEST_RUNTIME=/usr/local/bin/container

# Focused Compose + supervision run, also testing inherited image HEALTHCHECK:
make check FILTER=nativeSupervisionAndCompose \
  DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_BUILD=1

# Dockerfile app, host edits, PostgreSQL writes and persistence:
make test-native FILTER=nativeComposeDevelopment DOCKAIR_TEST_BUILD=1

# Build-free app + PostgreSQL + Redis with Watch, restarts and persistence:
DOCKAIR_TEST_COMPOSE_STACK=1 make test-native FILTER=nativeComposeStack
```

Use the path to the installed Apple `container` binary. The Apple service must already be running. The Compose test keeps registry credentials isolated while retaining the user's installed CLI plugin directories. See the exact tested versions and results in [VERIFICATION.md](VERIFICATION.md).

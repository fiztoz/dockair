# Compose verification matrix

## DockAir Compose CLI

With the gateway running, these commands start and remove the DNS example.

```sh
dockair compose -p dnsdemo -f examples/compose-dns/compose.yaml up -d --wait
dockair compose -p dnsdemo -f examples/compose-dns/compose.yaml down
```

The Compose plugin resolves the file, environment and defaults with `docker compose config --format json`.
DockAir validates the resulting project and sends Engine requests through `--socket` or `DOCKAIR_SOCKET`.
In a shell command or `CMD-SHELL` health check, write `$$REVISION` to expand `REVISION` inside the container.
Use `${REVISION}` for interpolation from the host. Dollar signs inside an interpolated value are preserved.
[Docker Compose config serialization](https://github.com/docker/compose/blob/v5.8.0/cmd/compose/config.go#L193-L195)

### Start a shared network namespace with Docker Compose

The stock gateway gives each service its own VM. For a project that uses
`network_mode: service:db`, start a separate DockAir gateway and select its
Compose project by name. Run these commands from the DockAir checkout with
Apple Container running and the example's ARM64 images available locally.
Use a new data directory on the same APFS volume as the stock image
snapshots. Install the optional pod bundle as described in [installation](INSTALLATION.md#opt-in-to-linuxpod-from-an-installed-command); it needs Python 3, the stock cached ARM64 kernel and vminit, and local ARM64 service images.

```sh
export DOCKAIR_HOME="$HOME/.dockair-pgwork"
export DOCKAIR_SOCKET="$DOCKAIR_HOME/docker.sock"
export DOCKAIR_ENGINE_POD_PROJECT=pgwork
export COMPOSE_PROJECT_NAME="$DOCKAIR_ENGINE_POD_PROJECT"
unset DOCKER_CONTEXT
export DOCKER_HOST="unix://$DOCKAIR_SOCKET"
export COMPOSE_FILE="$PWD/examples/compose-pod/compose.yaml"
export POD_DB_PASSWORD="${POD_DB_PASSWORD:-$(openssl rand -hex 24)}"

dockair start
docker compose create --pull never
docker compose ps -a
docker compose up --pull never -d
docker compose exec -T app python --version
docker compose stop
docker compose start
docker compose down
dockair stop
```

To manage the project with DockAir's orchestrator, start a fresh project on
the selected gateway with `dockair compose -p pgwork -f examples/compose-pod/compose.yaml up -d`.
Use the same client for lifecycle commands on that project. Docker can inspect
the services and run commands in them. The installed CLI also ran the upstream
four-service fixture with multiple networks and published ports.
[Installed Mac checks](VERIFICATION.md#installed-compose-and-dev-containers-on-the-mac)

`DOCKAIR_ENGINE_POD_PROJECT` configures the gateway at startup.
`COMPOSE_PROJECT_NAME` tells the client which project label to submit. If
you pass `docker compose -p`, use that same name. The gateway uses the pod
backend only for the selected project's resources. Its image store is shared
with Apple Container. The example needs `python:3.12-alpine` and
`postgres:17.6-alpine`. Keep the same database password when bringing a
retained database back up.

`create` gives the services Docker IDs and pins their local image roots.
`ps -a` and `inspect` can find them before either entrypoint runs.
If a tag moves, `docker compose start` uses the image selected when
the existing container was created.
The first start prepares the registered members' VMs. Compose starts each
member through the Engine API. `stop` and `start` preserve the IDs, and
`down` removes the containers and project networks. A subsequent `up` gets
fresh IDs and can read the retained named volume. Use `down --volumes` to
remove the project's data as part of teardown. To replace the app while
PostgreSQL keeps serving, run `docker compose up -d --no-deps --force-recreate app`.
With DockAir's orchestrator, edit the app configuration and run
`dockair compose up -d app` on the selected project. Keep its namespace
owner and existing mounts. The replacement can add an explicit host directory
bind at a new destination. The VM verifies the directory identity and grants
the requested access to the replacement app.

To add a diagnostics service to a running project, set its
`network_mode: service:db` to an existing owner and run
`dockair compose up -d observer` using the new service's name. The service can
start with its image alone or reuse a directory already shared with that VM.
For example, it can mount the app's workspace read-only at a different path.
A service with its own network namespace can also start while the project
is running. Declare it on an existing project network, then run
`dockair compose up -d worker` with its service name. Its separate VM can
mount a new host directory, attach a dedicated named volume, and publish a
TCP port. Existing services on the same network can resolve the new service
and its aliases. Removing the service withdraws those names and closes its
host port.
[Live VM and database verification](VERIFICATION.md#adding-an-independent-service-to-a-running-project)

To move a worker with its own VM between existing project networks, edit
the worker's `networks` and run `dockair compose up -d --no-deps worker`
or `docker compose up -d --no-deps worker` with the client that created the project.
Compose replaces the worker. Its named volume persists and unrelated
services keep their connections. Use `docker compose port worker 8080` to look up
a dynamically published port after the change.
[Worker network changes](VERIFICATION.md#moving-a-worker-between-project-networks)

For a database with a `network_mode: service:db` app, edit the database's
`networks`, then run a project-wide `dockair compose up -d` or
`docker compose up -d` with the client that created the project. Compose stops
the app and database and starts their replacements on the new network.
Clients using the database need to reconnect. Other VMs keep serving.
A targeted `--no-deps db` update is refused while the app still uses the
old namespace. This workflow requires the opt-in gateway and networks
that already belong to the running project.
[Shared namespace verification](VERIFICATION.md#moving-postgresql-with-a-shared-network-namespace)

When you delete the diagnostics service from the YAML, use
`dockair compose down --remove-orphans` to tear down the project. DockAir
removes its undeclared service before the namespace owner. An inactive
profile still declares its services. Add `--volumes` to remove the project's
declared named volumes as part of that teardown.

Existing Docker directory
volumes from this gateway home can be declared `external: true`. Compose
preserves them through `down --volumes`. VS Code uses this for its editor cache.
[Editor setup](DEVCONTAINERS.md#open-the-local-checkout-in-vs-code) · [Backend requirements and limits](../runtime/pod/README.md#docker-engine-lifecycle-for-one-compose-project) · [Native verification](VERIFICATION.md#cold-starts-through-docker-compose-and-dev-containers)

### Coverage of upstream Compose projects

In a separate November 28 service-field check, the schema pinned by Docker
Compose 5.8.0 contained 94 named service properties. The stock DockAir
parser recognized 48 directly, including terminal, hostname, supplemental
group, DNS and lifecycle hook settings. We tested one nondefault example
for each of the other 46 with `docker compose config --format json`. Two source fields,
`env_file` and `extends`, became environment values that DockAir already
handles. The remaining 44 survived normalization. For example, Compose
read a `label_file` and emitted its label value, but kept the file path
under the `label_file` key, which DockAir rejected at that checkpoint.
[Pinned service schema](https://github.com/compose-spec/compose-go/blob/v2.17.0/schema/compose-spec.json)

DockAir Compose now recognizes all 94 service properties, as described in [Service field support](#service-field-support). No field is
silently dropped. Each one is either applied, accepted only when its value
matches what every DockAir container already does, or rejected before any
project resource exists with the reason it cannot work.

### Service field support

For each Engine-backed field, DockAir Compose builds the same container create
request as Docker Compose 5.8.0. The gateway then makes the same decision for
DockAir Compose, Docker Compose and the Docker CLI, and names the reason when it
refuses a setting. Default and zero values always pass. Each container is its
own Apple Container VM, so host namespaces, cgroup controls and host devices
have nothing to attach to.

| Fields | DockAir behavior |
| --- | --- |
| `privileged` | Grants every capability, the same as `cap_add: [ALL]` |
| `logging` | The `json-file` driver is accepted. DockAir warns that it does not rotate logs with `max-size` or `max-file`. Other drivers are refused |
| `security_opt` | `no-new-privileges` is accepted with a warning, because Apple Container cannot set it. Other options are refused |
| `attach` | Accepted. `dockair compose up` never follows service output, so there is nothing to select |
| `pull_refresh_after` | Accepted. Docker Compose 5.8.0 does not read it either, and `pull_policy: refresh` pulls on every `up` |
| `cgroup`, `ipc`, `userns_mode`, `isolation`, `pids_limit`, `memswap_limit`, `oom_kill_disable`, `oom_score_adj`, `mem_swappiness` | Only values that match what every DockAir container already has are accepted: `cgroup: private`, `ipc: private` or `shareable`, `userns_mode: host` (Apple Container creates no user namespace), `isolation: default` in any case, an unlimited `pids_limit` (zero or negative), `memswap_limit` of `-1` or equal to `mem_limit` (guests have no swap device), `oom_kill_disable: false`, `oom_score_adj: 0` and `mem_swappiness: -1` |
| `cpu_shares`, `cpu_period`, `cpu_quota`, `cpu_rt_period`, `cpu_rt_runtime`, `cpuset`, `cpu_count`, `cpu_percent` | Refused. Size a service with whole vCPUs through `cpus`. `cpu_count` and `cpu_percent` are Windows settings |
| `mem_reservation` | Refused. `mem_limit` fixes the VM memory |
| `deploy.resources` | `limits.memory` and whole `limits.cpus` size the VM. As in Docker Compose, CPU, pids and generic resource reservations are left out of the request because they only guide Swarm scheduling, and a `limits.pids` of zero or less is ignored. Memory and device reservations and a positive `limits.pids` are refused like `mem_reservation`, `devices` and `pids_limit` |
| `pid`, `uts`, `volumes_from` | Refused. Namespaces and anonymous disks cannot be shared between VMs. Share data through named volumes |
| `devices`, `device_cgroup_rules`, `gpus` | Refused. Apple Container passes no host devices, CDI devices or GPUs into a VM |
| `blkio_config`, `cgroup_parent`, `storage_opt`, `sysctls`, `annotations`, `runtime`, `domainname` | Refused, each with its reason |
| `umask` | Refused, as Docker Compose does for any Docker Engine before 29.8. DockAir reports Engine 26.1.0 |
| `external_links` | Refused. Links must name services of the same project and network |
| `pre_start` | Refused. Docker Compose shares the service volumes with each hook through `volumes_from`. Use a one-off service and `depends_on` with `condition: service_completed_successfully` |
| `use_api_socket` | Refused. Bind-mount `/var/run/docker.sock` instead. DockAir connects it to its own socket, without injecting registry credentials |
| `models`, `provider`, `credential_spec` | Refused. They need Docker Model Runner, a Compose provider plugin or a Windows host |

A service without `mem_limit` gets Apple Container's default 1 GiB VM, where Docker would let it use all of the engine's memory. Give memory-hungry services an explicit limit. [Default memory](COMPATIBILITY.md#deliberate-limits)

DockAir Compose prints each warning the gateway returns while creating a container. On the opt-in pod backend, the pod's own limits are also checked before any project resource is created.

An offline check passed 40 upstream fixture files individually through Docker Compose
5.8.0 and DockAir. Docker Compose normalized 37 as standalone projects. DockAir
accepted 34 of those 37 project models, up from 32. The two additions declare
`build.privileged` and `build.entitlements`. Three source files needed another
file or were intentionally invalid.
Each check used an unavailable gateway socket and stopped before creating resources.

In the offline check, three normalized projects failed ordinary `dockair compose up` validation. One uses
`network_mode: service:db` to share another container's Linux network
namespace. One requests `linux/386`. The third deliberately requests
`unsupported/unsupported` to exercise Compose's platform error path.
The shared-namespace project also ran unchanged through installed `dockair compose up -d`,
through ordinary Docker Compose on the selected pod gateway and through the explicit
`dockair compose pod up --project-networking` command.
[Cold Docker Compose run](VERIFICATION.md#cold-starts-through-docker-compose-and-dev-containers) · [Explicit pod run](VERIFICATION.md#four-service-compose-project-networking)

The upstream platform tests distinguish two outcomes. The `linux/386` build
is expected to succeed and print its target. Standalone `dockair compose build`
passed with the original fixture on the stock Mac worker. The `unsupported/unsupported` case is
expected to fail. DockAir also rejects it, during model validation. Docker
Compose 5.8.0 normalized both files in a socket-free check on this Mac.
[Upstream build assertions](https://github.com/docker/compose/blob/v5.8.0/internal/e2e/build_test.go#L307-L356)

The positive fixture runs its shell command on `$BUILDPLATFORM` and copies
the resulting log into the target Alpine image. Docker inspected and saved
the image. Its filesystem contained the ARM64 build log and an x86 ELF32
BusyBox. Stock Apple Container supports running ARM64 and AMD64 containers.
Across the corpus, 34 models pass ordinary `up` validation, one additional
project runs on the selected pod backend, and one additional build fixture
passes its standalone build. This gives 36 of 37 normalized fixtures with
a positive path. The last fixture intentionally requests an invalid build.
[Native build result](VERIFICATION.md#cross-build-docker-composes-32-bit-alpine-fixture)

The count measures model acceptance. Six projects from the earlier
26-to-32 increase also ran on the stock Mac worker. Both newly accepted
upstream build projects ran unchanged on separate workers, and their loaded
Alpine images ran with ordinary container capabilities.
[Native project results](VERIFICATION.md#upstream-compose-builds-and-host-backed-named-volumes) · [Build entitlement results](VERIFICATION.md#named-builders-and-dev-container-workspaces)

The sample was every regular file under Compose 5.8.0's `internal/e2e/fixtures`
with `compose` in the filename and a `.yaml` or `.yml` suffix. Set `TEST_DIR`
to an existing absolute directory for the project's local bind volume. For each file,
first run `docker-compose -p offlineaudit -f FILE config --format json`. For
valid files, `dockair compose --socket /dev/null/dockair-audit.sock -p offlineaudit
-f FILE up -d` reaches the unavailable socket when DockAir accepts the model.
[Upstream fixture directory](https://github.com/docker/compose/tree/v5.8.0/internal/e2e/fixtures)

### Build an image from a sibling service

When a Dockerfile says `FROM base`, map its `base` context to a Compose
service with `additional_contexts`. For example:

```yaml
services:
  tools:
    build: ./tools
  app:
    build:
      context: ./app
      additional_contexts:
        base: service:tools
```

`dockair compose build app` sends both recipes to Buildx in one build.
The app can consume the tools image before either image has been published.
`up --build -d app` starts the runtime dependencies declared by the app.
A build dependency alone does not start a container.
[Upstream sibling build example](https://github.com/docker/compose/blob/v5.8.0/internal/e2e/fixtures/build-dependencies/compose.yaml)

With no service argument, `dockair compose build` builds all active services
with recipes. It includes build contexts supplied by services in other
profiles. A missing runtime environment file or a dev workspace that uses
`network_mode: service:db` can still have its image built. Starting that
workspace on stock Apple Container requires each service to use its own
network namespace. If the application can connect to `db` by name, place
both services on the same Compose network and use `db` as its database host.

The opt-in `dockair compose pod up` starts two Linux/ARM64 services that share
loopback through `network_mode: service:db`. A DockAir gateway using the same
data directory exposes both members to Docker. `docker compose ps -q app`
returns the editor's full container ID. Use `dockair compose pod down` to
stop the shared VM. [Compose pod example](../examples/compose-pod/README.md)

For project-owned Compose networks and published IPv4 TCP ports, opt in to
project networking instead:

```sh
dockair compose -p myproject -f compose.yaml pod up --project-networking
dockair compose -p myproject -f compose.yaml pod port web 80
dockair compose -p myproject -f compose.yaml pod down
```

The port command prints the host address and assigned port for the service's
published target. An unspecified host address binds to `0.0.0.0`. Services on
a shared network resolve service names and aliases; a service using
`network_mode: service:NAME` shares its owner's namespace. This mode needs
locally prepared Linux/ARM64 images and Go 1.22 or later, supports up to 32
active services, and cannot be combined with live replacement.
[Prerequisites and networking limits](../runtime/pod/README.md#project-networking)

For live replacement of the database provider, opt in on the initial boot with
`dockair compose pod up --live-replacement`. Later, after changing its image,
ordinary `pod up` replaces its root while retaining the data volume; the mount
layout must stay the same. [Requirements and limits](../runtime/pod/README.md)

To use a particular Buildx worker, pass its name to the build command.

```sh
dockair compose build --builder my-worker app
```

The explicit flag takes precedence over `BUILDX_BUILDER`. With neither
setting, DockAir uses the gateway's default builder. Both direct builds
and linked sibling builds use the selected worker. The result loads into
the image store behind the selected DockAir socket.

DockAir passes `build.entitlements` for `network.host` and
`security.insecure` to BuildKit. Compose's `build.network: host` requests
`network.host`. Setting `build.privileged: true` requests
`security.insecure` for Dockerfile steps that use it. The selected
BuildKit daemon must also allow each requested entitlement.

A 33.05-second native test used two private stock Apple workers. An ordinary
build succeeded on the restricted worker, which then refused both
`network.host` and `security.insecure`. On the worker that allowed them, a
direct build selected by `--builder` ran in the worker's network namespace.
A linked Bake build selected by `BUILDX_BUILDER` reused the same worker boot
ID and the UUID generated by the cached Dockerfile step. Both loaded images
ran through DockAir. Cleanup restored the native inventory, including 40
image references.
[Native builder selection test](../Tests/DockAirCoreTests/NativeComposeBuilderSelectionTests.swift)

Use `build.dockerfile_inline: |` to put the Dockerfile in the Compose file.
Its `COPY` instructions still read files from `build.context`, subject to
`.dockerignore`. For builds that use `RUN --mount=type=ssh,id=build`, declare
the matching grant under `build.ssh`, such as `["build=${SSH_AUTH_SOCK}"]`.
[Upstream inline Dockerfiles](https://github.com/docker/compose/blob/v5.8.0/internal/e2e/fixtures/watch/compose.yaml) · [Upstream SSH build](https://github.com/docker/compose/blob/v5.8.0/internal/e2e/fixtures/build-test/ssh/compose.yaml)

### Limit restarts after a failing command

Set `restart: on-failure:2`, or use
`deploy.restart_policy: {condition: on-failure, max_attempts: 2}`.
The deploy form takes precedence if both are set. The failing service in
Compose's upstream example printed `world` three times, once on its
initial run and once per retry. It then stayed exited with status 1.
The local supervisor supports the condition and retry count. Swarm's
`delay` and `window` settings produce an unsupported-option error.
[Upstream retry example](https://github.com/docker/compose/blob/v5.8.0/internal/e2e/fixtures/attach-restart/compose.yaml)

### Run a command in a service

Use the service key from the Compose file, including when it defines a
custom `container_name`. For example, start the multiple-network example
and send a request from its client to the frontend alias.

```sh
dockair compose -p multinet -f examples/compose-multinet/compose.yaml up -d --wait
dockair compose -p multinet -f examples/compose-multinet/compose.yaml exec -T client wget -qO- http://frontend.internal:8080/
dockair compose -p multinet -f examples/compose-multinet/compose.yaml down
```

For an interactive shell, use `dockair compose exec SERVICE sh`. For a
pipeline, use `-T` and supply the Compose file on disk so the command can
read standard input. Put `-e KEY=value`, `-w /path` and `-u uid:gid` before
the service name. The remaining arguments go to the guest command, and
its exit status goes back to the calling shell. DockAir checks that the
running container belongs to the requested project and service.

Use `exec -d` for a background job. The stock test started one job that
waited for a file, then signaled it from a second exec and verified its
output. Reproduce the pipe, terminal and detached cases with
`DOCKAIR_TEST_COMPOSE_EXEC=1 make test-native FILTER=nativeDockAirComposeExec`.

### Set a service hostname, groups and DNS

On stock Apple Container, a networked service can set a single-label
hostname and add numeric Linux group IDs for access to group-owned files.
On a project network, DockAir's service resolver also accepts search
domains and resolver options.

```yaml
services:
  editor:
    image: python:3.12-alpine
    command: ["sleep", "infinity"]
    hostname: dev-shell
    user: "1000:1000"
    group_add: ["2345"]
    dns_search: [dev.test]
    dns_opt: ["ndots:0", "timeout:1"]
```

For a service that needs a specific nameserver, use `network_mode: bridge`
and set `dns` to its IP address. The built-in bridge uses the guest's
configured nameservers. DockAir-managed project networks use the service
DNS helper. The opt-in pod backend currently rejects these five settings
when enabled. [Service-settings verifier](../examples/compose-migration/verify-service-settings.py)

### Attach to a running service's main process

Set `stdin_open: true` for a service that takes input throughout its
lifetime. Add `tty: true` for a service that expects a terminal. For
example, save this as `compose.yaml` and run the commands below.

```yaml
services:
  console:
    image: alpine:3.22
    command: ["sh"]
    stdin_open: true
    tty: true
```

```sh
dockair compose -p shell-demo up -d
dockair compose -p shell-demo attach --detach-keys ctrl-x,ctrl-y console
```

Press Ctrl-X then Ctrl-Y to detach. Repeating the attach command returns
to the same shell. Use `--index 2` for replica 2, `--no-stdin` to observe
output, and `--sig-proxy=false` to keep client signals local. With an
explicit project name, attachment works from another directory. Run
`dockair compose -p shell-demo down` from the project to remove the service.

The two settings are independent. A service with `stdin_open: true` and
no TTY can take input from successive pipe clients. A one-off
`dockair compose run -T` can use pipes even when its service declares a
terminal. Primary-process terminals are supported on stock Apple Container.
[Live terminal checks](VERIFICATION.md#compose-service-terminals-and-reattachment)

### Run commands when a service starts or stops

Use `post_start` to run a command after a service starts and `pre_stop`
to run one before an explicit Compose stop or teardown. For example, this
service records startup and shutdown events in a named volume.

```yaml
services:
  worker:
    image: alpine:3.22
    command: ["sleep", "3600"]
    volumes: ["audit:/audit"]
    post_start:
      - command: ["/bin/sh", "-c", "echo started >> /audit/events"]
    pre_stop:
      - command: ["/bin/sh", "-c", "echo stopping >> /audit/events"]
volumes:
  audit: {}
```

Hooks run inside each affected container in declaration order. They
inherit its user, working directory and environment. Each hook can
override those with `user`, `working_dir` and `environment`. An unchanged
`up` on a running container leaves its hooks alone. An explicit `restart`
of a running service runs both lists. A failing hook stops the rest of its
list and reports the service, exit status and diagnostic. After a failed
`pre_stop`, correct the hook and run `down` again.

The stock backend supports unprivileged hooks. An ordinary process exit
or a replacement during `up` skips the old container's `pre_stop`. A
one-off `run` executes `post_start` after it starts. DockAir retains
one-offs through `down --remove-orphans`. Use `run --rm` for disposable
jobs. The opt-in pod backend rejects lifecycle hooks.
[Native hook verifier](../examples/compose-migration/verify-lifecycle-hooks.py)

### Run a one-off migration or test

Use `dockair compose run --rm SERVICE [COMMAND...]` to create a separate
container from a service definition. With the migration example's Python
image cached, these commands execute its SQL migration, query the result
from a second job, and remove the example's volume.

```sh
dockair compose -p migration-demo -f examples/compose-migration/compose.yaml run --rm -T migrate
dockair compose -p migration-demo -f examples/compose-migration/compose.yaml run --rm -T migrate \
  python3 -c 'import sqlite3; print(sqlite3.connect("/data/app.sqlite").execute("select body from messages where id=1").fetchone()[0])'
dockair compose -p migration-demo -f examples/compose-migration/compose.yaml down --volumes
```

DockAir starts the selected service's dependencies and waits for their
declared conditions. Use `--no-deps` to skip dependency startup.
The job inherits the service environment and mounts. Use `-e`, `-u` and
`-w` before the service name to override environment, user and working
directory. In a pipeline, `-T` keeps stdout and stderr separate and passes
the job's exit status back to the shell. Use `-d` to print a container ID
and continue in the background.

Use `--entrypoint` before the service name to replace its startup program.
For example, this job prints the Python version from the migration image:

```sh
dockair compose -f examples/compose-migration/compose.yaml run --rm -T --entrypoint python3 migrate --version
```

The option accepts quoted arguments. An override with no following command
drops the service's configured command. `--entrypoint= SERVICE COMMAND`
clears the service entrypoint so the job can run `COMMAND` directly.

Jobs get their own names by default. Use `--service-ports` to publish
the service's ports or `--use-aliases` to opt into its network aliases.
A fixed host port must be free. For a retained job, remove its container
with `docker rm` when finished. A running job and a service that use the same
volume at the same time need storage that supports concurrent access.
[Shared named volumes](#share-a-named-volume-between-running-services)

### Select project files and services

Pass `-f` more than once to merge project files in order. A later file can override a base service
or add a new one. `-f -` reads a layer from standard input. Repeated `--env-file` flags apply in
order during interpolation. `--project-directory` sets the base for relative host paths. For example,
a team can keep its shared stack in `compose.yaml` and its optional tooling in `compose.dev.yaml`.

```sh
dockair compose -f compose.yaml -f compose.dev.yaml --env-file .env.dev --profile tools up -d --wait
dockair compose -f compose.yaml -f compose.dev.yaml --env-file .env.dev --profile tools down
```

Services without a profile start by default. Repeat `--profile` to add groups, or name a service
directly, as in `dockair compose up -d --wait debugger`. A named service starts with its dependencies,
including when its profile is inactive. If you started a profiled service by name, enable its
profile when removing it, for example `dockair compose --profile tools down`. Use the same project
files and name with `--profile '*' down` to remove services across all profiles. For a named
Watch service, enable its profile explicitly. [Compose profiles](https://docs.docker.com/compose/how-tos/profiles/) · [File precedence and relative paths](https://docs.docker.com/compose/how-tos/multiple-compose-files/merge/)

Before creating new containers, `up` resolves their images. For image-only services,
the default policy and `pull_policy: missing` pull an absent image using the Docker client's
credential helper. Set `pull_policy: never` to require a local image for an image-only service.
For a service with a local Dockerfile, see [Build from a checkout](#build-from-a-checkout).
Each image service can join up to four declared project bridge networks with per-network aliases, the
built-in `network_mode: bridge`, or use `network_mode: none`. The command supports local named volumes, host bind mounts,
multiple service replicas, process and environment settings, health checks, restart policies without retry counts, whole
vCPUs, memory limits and the `service_started`, `service_healthy` and `service_completed_successfully` dependency conditions. The CLI checks
the normalized options before creating resources. For the local volume driver, `driver_opts.type: ext4`
requests a Linux disk and `size: 1G` sets its capacity. `type: directory` requests a shared host
directory. Use `type: none`, `o: bind` and an absolute `device` path to use
an existing Mac folder. Rerunning `up` with a different type, capacity or
bind device stops before changing the existing volume.
External declarations can reference existing resources on the selected DockAir gateway. Other volume drivers require standard `docker compose`.

#### Legacy service links

Use `links: [postgres]` or `links: ["postgres:database"]` when the
linking service uses one DockAir-managed network shared with the target
service in the same Compose project. A link starts its dependency first.
An explicit `depends_on` condition such as `service_healthy` still controls
when the linking service starts.

On a project network, peers can already resolve the service name `postgres`.
Docker Compose also generates the replica alias `postgres-1` for the first
linking container. DockAir publishes that alias, and any explicit link alias
such as `database`, in the linking container's DNS view. The resolver updates
the view when it observes the container's address and follows the linked
service when Compose recreates it under the same container name.
`docker inspect` reports the requested links in both `HostConfig.Links` and
`NetworkSettings.Networks.<network>.Links`.

The gateway accepts up to 128 expanded link entries on the endpoint. It
rejects links on the built-in bridge, links from a container attached to
multiple networks, links to another project, and links in Engine-managed
pods. Recreate the container to change its links or network membership.
[Docker Compose service links](https://docs.docker.com/reference/compose-file/services/#links)

#### Internal networks

Declare `networks: {private: {internal: true}}` and attach each private
service to `private`. DockAir creates an Apple host-only network. Peers on
that network can exchange traffic by service name. A service attached only to
the internal network retains its requested port bindings in `HostConfig`,
but DockAir installs no host listener. Apple permits direct communication
between the Mac and the guest IP on a host-only network.

For a service that needs internet access as well as private peers, attach it
to a second, routed Compose network. DockAir uses the routed interface for
outbound traffic and published ports. An existing project network with a
different isolation setting must be removed before recreating it. External
networks retain their owner's settings.

```sh
DOCKAIR_TEST_COMPOSE_INTERNAL_NETWORK=1 DOCKAIR_TEST_COMPOSE_INTERNAL_EGRESS=1 \
  make test-native FILTER=nativeDockAirComposeInternalNetwork
```

The egress check uses unauthenticated DNS and TCP connections to Docker Hub.
Omit the egress variable for the local peer, port and subnet checks.

#### Network priorities and fixed MAC addresses

Use `priority` to choose the primary network reported by `docker inspect` in
`HostConfig.NetworkMode`. Use `gw_priority` to choose the guest's default IPv4 route.
Both settings default to zero. In this example `front` is the primary network and
receives the service MAC, while outbound traffic uses the gateway on `back`.

```yaml
services:
  client:
    image: alpine:3.22
    command: [sleep, "600"]
    mac_address: "02:00:00:00:00:01"
    networks:
      front: {priority: 10}
      back: {gw_priority: 10, mac_address: "02:00:00:00:00:02"}
networks:
  front: {}
  back: {}
```

The highest `priority` wins. Ties use the alphabetical Compose network key, such
as `front`. Among routed networks, the highest `gw_priority` wins independently. For equal gateway
priorities on equivalent IPv4 bridges, DockAir uses the alphabetical Docker
network name, including any top-level network `name` override. Existing
containers whose stored endpoints predate priority metadata retain their original
primary-first route. DockAir also retains that ordering for projects whose
normalized network declarations omit both priority settings.
[Compose network priority](https://docs.docker.com/reference/compose-file/container-spec/#priority) · [Compose gateway priority](https://docs.docker.com/reference/compose-file/container-spec/#gw_priority)

A network-level `mac_address` applies to that attachment. If you set both a
service MAC and a MAC on its primary network, use the same value for both.
DockAir accepts nonzero, 48-bit unicast addresses on declared network attachments.
Run `dockair compose exec -T client ip -4 route show default` to inspect the route.
[Native route, MAC and DNS results](VERIFICATION.md#compose-network-priority-on-stock-apple-container) · [Compose service MAC addresses](https://docs.docker.com/reference/compose-file/container-spec/#mac_address) · [Compose network MAC addresses](https://docs.docker.com/reference/compose-file/container-spec/#mac_address-1)

Set `container_name` when a tool needs a fixed Docker container name. For example,
`container_name: orders-api` on service `backend` lets a peer on the project's
bridge look up either `backend` or `orders-api`. Use the service key in
`dockair compose stop backend` and the container name in `docker inspect orders-api`.
Each name must be free on the gateway. DockAir reserves the same name with a
`-next` suffix while replacing a service. To change the name of an existing
service, run `down` with its original configuration first.

Bind sources resolve relative to the Compose project directory. Files and directories can be
mounted read-only or read-write. A missing source becomes a directory by default, including
with short syntax such as `./output:/out`. To catch a misspelled source, use long syntax and
set `bind.create_host_path: false`. Bind propagation and recursive mount options are unsupported.
`down --volumes` preserves host bind sources. [Docker Compose mount behavior](https://github.com/docker/compose/blob/v5.8.0/pkg/compose/create.go#L1094-L1109)

For code on the Mac and dependencies inside Linux, combine `./checkout:/app` with a
target-only volume such as `/app/node_modules` in the service's `volumes` list. Mounting the
volume hides the Mac's `node_modules` files at that guest path. Repeated `up` and a service
recreation reuse the same anonymous disk. `down --volumes` removes the attached disk.
Ordinary `down` retains it, and a fresh `up` creates a new one. Use a named volume when the
same data must be reattached after `down`. [Docker Compose teardown](https://docs.docker.com/reference/cli/docker/compose/down/)

To repeat the workspace test with the release gateway, start Apple Container, cache `alpine:3.22`,
and run `make build` followed by
`DOCKAIR_TEST_COMPOSE_ENGINE=1 make test-native FILTER=nativeDockAirComposeAnonymousWorkspaceVolume`.
This case passed in 37.720 s on the stock runtime. A file in the Mac's `node_modules` stayed on
the Mac and a guest-created file survived service recreation on its original Linux volume.

With the cached `node:22-alpine` image,
`DOCKAIR_TEST_COMPOSE_ENGINE=1 make test-native FILTER=nativeDockAirComposeOfflineNodeDependencies`
starts with no host `node_modules` directory. In a networkless guest, npm installs a local
`file:` dependency with `--offline --install-links`. Node loaded the installed package both
before and after service recreation. The Mac retained an empty `node_modules` directory
after teardown. On this Mac the test passed in 43.762 s.

When a workspace needs a specific cache hint, use long bind syntax and set `consistency`
alongside `source` and `target`. DockAir forwards `cached` and `delegated` to the gateway and
rejects explicit strict consistency. Docker Compose 5.8 drops cache hints when normalizing a
short YAML bind such as `.:/app:consistent`. [Workspace behavior](DEVCONTAINERS.md#workspace-consistency-on-stock-apple-container)

`ports` supports fixed and automatically assigned IPv4 TCP/UDP host ports.
For example, `"127.0.0.1::5173"` assigns a host loopback port for guest
port 5173. Repeated `up` preserves that binding. `expose` adds container
ports and ranges to Docker inspection. Ranged host allocation, IPv6 binds
and publication on a networkless VM are unsupported. The
[Vite example](../examples/vite-hmr/README.md) uses DockAir Compose, a
read-only bind and an automatic port to serve a real browser.

### Run a migration before the app

The `up -d` operation starts dependencies first. For a one-shot migration, set
`depends_on.migrate.condition` to `service_completed_successfully` on the app. DockAir waits
for the migration to exit with code 0 before starting the app, including without `--wait`.
A nonzero exit reports the service name and exit code. To bound readiness waits,
run `dockair compose up -d --wait --wait-timeout 240`. Each dependency check
gets a fresh timeout. Once startup finishes, all selected services share one
240-second deadline for final readiness. `start --wait` accepts the same
option. Without `--wait`, a positive timeout still applies to dependency
checks. Omitting the timeout or setting it to zero leaves readiness waits
unlimited. Timing out or interrupting `up` leaves a running migration
available to inspect.
The [SQLite migration example](../examples/compose-migration/compose.yaml) uses a named volume
to share the committed data with an HTTP service.

Short-form `depends_on: [setup]` and the long-form `service_started`
condition order startup. The app can start after the setup process has
already exited, even with a failing exit code. Use
`service_completed_successfully` when a failed migration must block the
app. If that job has several replicas, the first exited replica observed
by Compose supplies the result while a sibling may still be running.

With `--wait`, a successful exit satisfies readiness for a completion dependency. Other services
must be healthy, or running if they have no health check. Repeating `up` restarts an exited migration
in its existing container, so its migration command must tolerate reruns. An unchanged running app
keeps its container ID and published port. [Docker Compose readiness conditions](https://github.com/docker/compose/blob/v5.8.0/pkg/compose/start.go#L137-L149) and [repeat startup behavior](https://github.com/docker/compose/blob/v5.8.0/pkg/compose/reconcile.go#L1220-L1228)

Set `required: false` on a `depends_on` edge when the app can run without
that dependency. For example, a developer can use a diagnostics service
when its profile is active. Declare the service in the file even when its
profile is off. If an active optional job exits unsuccessfully, or an
optional service fails its health check, ordinary `up -d` warns and starts
the app. Adding `--wait` also checks project readiness, so that command can
exit unsuccessfully while the app is already serving. When two selected
services wait on the same condition, a required edge makes their shared
wait mandatory. Keep migrations required
when the application cannot run against the old schema.

On stock Apple Container, the SQLite example's invalid migration exited with code 1 and the app
never started. After correcting the SQL, `up -d --wait` served committed data over the published
HTTP port. A second `up -d` added a second migration record with the same job ID. The app kept
its original start time, ID, port and volume. `down --volumes` restored the initial inventory.
Reproduce with `DOCKAIR_TEST_COMPOSE_MIGRATION=1 make test-native FILTER=nativeDockAirComposeMigrationLifecycle`.

### Scale a service

Set `scale: 2` or `deploy.replicas: 2` on a service to keep its desired count in the project.
Use `up --scale SERVICE=COUNT` to override it for that invocation. Zero removes the
service's containers while keeping its named volumes.
The first replica keeps its name and container ID when you add a second. Use a loopback
mapping such as `127.0.0.1::8080` to give each replica its own host port. Peers on
the project network can resolve the service name to the running replicas' addresses.

Point the Docker CLI at the same DockAir socket and cache `python:3.12-alpine`
before running the example, which sets `pull_policy: never`.

```sh
dockair compose -p demo -f examples/compose-replicas/compose.yaml up -d --wait --scale web=2
dockair compose -p demo -f examples/compose-replicas/compose.yaml exec -T --index 2 web hostname
docker port demo-web-2 8080/tcp
dockair compose -p demo -f examples/compose-replicas/compose.yaml down --volumes
```

`exec` defaults to replica 1. `stop`, `start` and `watch --no-up` use the instances
present on the gateway, including replicas added by an earlier CLI override. A later
`up` uses the count in the file unless you pass the override again. A fixed
`container_name` or a fixed published port limits a service to one instance.

Each replica gets its own anonymous volume at a target such as `/cache`. Configuration
changes reuse that replica's volume. Scaling down detaches its anonymous volume and
scaling up again creates a new one. Use a named directory volume for data all
replicas need to share. An ext4 volume permits one running VM at a time.
[Replica example](../examples/compose-replicas/compose.yaml) · [Compose up](https://docs.docker.com/reference/cli/docker/compose/up/) · [Compose exec](https://docs.docker.com/reference/cli/docker/compose/exec/)

### Find resources by label

Add `labels` to a service, a managed network or a named volume. Teams can
use the same key on all three to find the resources for a checkout. For a
label such as `org.example.team: orders`, run the following commands
against the DockAir socket.

```sh
docker ps --filter label=org.example.team=orders
docker network ls --filter label=org.example.team=orders
docker volume ls --filter label=org.example.team=orders
```

A service label change takes effect when `dockair compose up` recreates
that service. Define image labels separately under `build.labels`. When
the labels of an existing managed network or volume differ from the file,
`up` reports a conflict and preserves the resource and its contents. Labels
on external resources belong to their owner. [Three-service example](../examples/compose-rebuild/compose.yaml)

A service can also load labels from files with `label_file`. Compose reads
the files in order, so a later file overrides an earlier one, and the
service's own `labels` override both. DockAir uses the labels that
`docker compose config` resolved and does not reopen the files. `up`
replaces the service when a resolved label or a label file path changes.
An edit that only adds a comment keeps the running container. When a label
file is missing, Compose fails before DockAir changes the running service.
One-off containers from `run` get the same labels.
[Native verification](VERIFICATION.md#compose-label-files) · [Verifier](../examples/compose-rebuild/verify-label-files.py)

### Mount a local config or secret file

Declare the file at the top level and grant it to the services that need
it. For example, the following database reads its initial password from
a file. Set `LOCAL_DB_PASSWORD_FILE` to an existing private file outside
any checkout shared with other services.

```yaml
secrets:
  db_password:
    file: ${LOCAL_DB_PASSWORD_FILE:?set LOCAL_DB_PASSWORD_FILE}
services:
  db:
    image: postgres:17.6-alpine
    environment:
      POSTGRES_USER: dockair
      POSTGRES_DB: development
      POSTGRES_PASSWORD_FILE: /run/secrets/db_password
      POSTGRES_INITDB_ARGS: --auth-host=scram-sha-256
    secrets:
      - source: db_password
        mode: 0444
```

A secret defaults to `/run/secrets/<key>` and a config to `/<key>`.
Long syntax accepts a custom target. Both are read-only file binds.
Docker inspection shows the host path. The file contents stay out of the
container configuration and its configuration hash. An in-place edit keeps
the same file mounted. After an editor atomically replaces a source, run
`dockair compose up -d --wait` to recreate the affected service with the new
file. PostgreSQL reads its initial password when it creates the database.
Changing an existing database user's password requires a database operation.

The grant applies to every process in the named service. Set `mode: 0444`
explicitly to share a private host file this way. The host file can stay
`0600`. Stock VirtioFS does not enforce private guest read modes on the
bind, so DockAir rejects an implicit grant of a private file and requests
for per-user read restrictions or UID/GID remapping. To revoke a running
service's access, remove its grant and recreate the service. Changing the
host mode alone can leave the running mount readable.
Missing files fail before startup. Teardown still works after a source has
been removed. If a service also binds its checkout, keep these files outside
that checkout to control which services can read them.

On stock Apple Container 1.7.1, the native check verified read-only access
in the granted service, absence in a peer, and selective recreation after
an atomic file replacement. Reproduce with
`DOCKAIR_TEST_COMPOSE_FILE_GRANTS=1 make test-native FILTER=nativeDockAirComposeFileGrants`.

### Use a file only during a build

List a top-level file secret under `build.secrets` to make it available to
a Dockerfile instruction. The optional `target` sets the BuildKit secret ID.
For example, a package manager can use a private npm configuration in one
build step.

```yaml
secrets:
  package_config:
    file: ${NPM_CONFIG_FILE:?set NPM_CONFIG_FILE}
services:
  app:
    build:
      context: .
      secrets:
        - source: package_config
          target: npmrc
```

```dockerfile
RUN --mount=type=secret,id=npmrc,target=/root/.npmrc,required=true npm ci
```

Keep the source outside the build context. DockAir forwards the selected
file through the BuildKit secret session. The running app gets a mount
only if it also declares a service-level grant. After building the image
with `dockair compose build`, `up -d --no-build` can use it without the
build-only secret file.

The stock native check used two synthetic files for a required build step.
A mismatched pair failed the build and kept the current service running.
The corrected build replaced it. The resulting image configuration and all
exported filesystem layers were free of the secret value. Reproduce with
`DOCKAIR_TEST_COMPOSE_BUILD_SECRETS=1 make test-native FILTER=nativeDockAirComposeBuildSecrets`.

### Attach to an existing network and volume

Use `external: true` to share a user-created DockAir bridge and a local named volume across
projects. The `name` is the existing Engine resource name. For example, an independent owner
can run `docker network create team-net` and `docker volume create --opt type=directory team-data`
against the same gateway. The directory driver option permits concurrent mounts by multiple guests.

```yaml
services:
  app:
    image: alpine:3.22
    command: ["sleep", "300"]
    networks: [backend]
    volumes: [files:/shared]
networks:
  backend: {external: true, name: team-net}
volumes:
  files: {external: true, name: team-data}
```

`dockair compose up -d --wait` checks that both resources exist before starting the project.
`dockair compose down --volumes` removes the consuming service and preserves the shared network,
volume, data and their owner's labels. The owner controls their eventual removal. External declarations
support custom bridges managed by this gateway and local named volumes. Built-in network names such
as `bridge`, independent Apple runtime networks and remote volume drivers are outside this workflow.

On stock Apple Container 1.7.1 the signed gateway and Compose CLI verified a Docker-created
provider and this external-resource configuration in **19.390 s**. The consumer reached the
provider by network alias over HTTP, read its seeded file, and wrote a second file back.
Repeated startup preserved the consuming container's ID. Two `down --volumes` calls left the
provider running on its original network with both files intact. If an older gateway cannot
protect a volume that the project now declares external, the new CLI rejects `down --volumes`
before stopping any project service.

```sh
DOCKAIR_TEST_COMPOSE_ENGINE=1 make test-native FILTER=nativeDockAirComposeExternalResources
```

### Share a named volume between running services

If two services need the same project-owned named volume at the same time,
declare the volume on both. DockAir Compose creates a shared host directory
when the volume has no explicit driver options. You can start the writer first
and bring up its read-only consumer later.

The native test starts Redis, saves a key to an RDB snapshot, then starts a
second service with the snapshot volume mounted read-only. The second guest
checks the RDB and its checksum while Redis keeps running. Run it with
`redis:7.4.5-alpine` cached on the Mac.

```sh
DOCKAIR_TEST_COMPOSE_ENGINE=1 make test-native FILTER=nativeDockAirComposeSharedVolumeSelection
```

When a consumer belongs to an optional profile, include that profile when
creating the volume or select `driver_opts: {type: directory}` explicitly.
DockAir preserves existing storage when the active services change. A
database that requires Linux ownership can use `type: ext4` and write its
backup into a separate shared volume for a sidecar.
[Volume backing and ownership](LINUX_VOLUMES.md#automatic-backing-for-named-volumes)

### Stop and resume services

Run `dockair compose stop app` to stop just the app while its database keeps running. Use
`dockair compose start --wait app` to resume its existing container and any stopped dependencies.
The app keeps its container ID, writable filesystem, mounts, image and command, even after you edit
the Compose file. Services that are already running keep serving. Use `up -d --wait` to create a
missing service, finish an interrupted replacement, or apply a changed configuration.

Run `dockair compose stop` to stop every service in the active project configuration in reverse
dependency order. To include every profile, use `dockair compose --profile '*' stop`. A service
named explicitly can be stopped with its profile inactive. Use `down` when you want to remove
the project's containers and networks.

The native check uses a profiled reader and a worker with a health check. It stops the reader,
changes the configured image and command, then starts it twice. It checks both guest-written
markers, the container IDs and the running worker's Linux boot ID. It also stops the whole project
and starts the reader with its worker dependency. Run with a release build, `alpine:3.22` cached
and Apple Container running.

```sh
DOCKAIR_TEST_COMPOSE_ENGINE=1 make test-native FILTER=nativeDockAirComposeStopsAndResumesSelectedServices
```

Set `stop_signal` and `stop_grace_period` when the application needs time to
flush writes during shutdown. For example, a service can handle `SIGUSR1`
and set `stop_grace_period: 3.75s`. Compose sends three whole seconds to the
Engine. An explicit zero requests immediate expiry. DockAir supports 0 to
3600 seconds. The stock-runtime check restored a file written by the signal
handler when the same container restarted.

For an application that expects a separate init process, set `init: true`.
The stock guest runs Apple's `/.cz-init` as PID 1 and launches the configured
workload as its child. With `init: false`, the workload itself runs as PID 1.

### Restart a dependency and its consumers

If an app must reconnect when its database is explicitly updated, put the
restart setting on the app’s dependency and choose its readiness condition.

```yaml
services:
  app:
    depends_on:
      db:
        condition: service_healthy
        restart: true
```

In this example, `dockair compose restart db` restarts the existing database,
waits for its health check, then restarts the existing app. Both keep their
container IDs and writable filesystems. Use `dockair compose restart --no-deps db`
to restart the database alone. An explicit restart follows opted-in consumers
through a chain. The container’s runtime restart policy is a separate setting.

During a project-wide `up -d`, replacing the database also stops and resumes
its direct opted-in app. Repeating the same `up` leaves both running. A named
`up -d db` selects the database and its prerequisites. A project-wide Watch
can restart the app on a database `restart`, `sync+restart` or `rebuild` rule.

Use `dockair compose up -d --no-deps app` when a service's dependencies
have pending configuration edits that should wait. This also works on a new
stock project when the app can start on its own. A later project-wide `up`
starts its dependencies and keeps an unchanged app container.
Naming only the database in `watch --no-up db` limits that scope as well.

### Set Linux capabilities for a service

Use `cap_add` and `cap_drop` to change the stock guest's default Linux capabilities.
For example, this worker starts with an empty set and adds permission to lock memory.

```yaml
services:
  worker:
    image: alpine:3.22
    cap_drop: [ALL]
    cap_add: [IPC_LOCK]
```

DockAir accepts names such as `ipc_lock` and `CAP_IPC_LOCK` and checks them before creating
project resources. Both DockAir and Docker Compose 5.8 send sorted, deduplicated names to the
Engine. In this example, `docker inspect` reports `HostConfig.CapDrop` as `["ALL"]` and
`HostConfig.CapAdd` as `["CAP_IPC_LOCK"]`. [Moby client capability normalization](https://github.com/moby/moby/blob/client/v0.6.3/client/container_create.go#L74-L108)

On the next `up`, DockAir preserves the running container if you only reorder entries,
change their case or add a duplicate spelling of the same capability. Docker Compose 5.8
includes declaration order in its service hash, so reordering two distinct entries
recreates its container even when the guest receives the same capabilities.
[Docker Compose service hash](https://github.com/docker/compose/blob/v5.8.0/internal/confighash/hash.go#L180-L193)

### Apply a service configuration change

After editing a service's environment, command, ports or mounts, run `dockair compose up -d --wait` again.
DockAir stages a replacement for each changed service. Unchanged running siblings keep their containers.
When a local tag points to a new image, DockAir compares the manifest for the service's
platform. Rebuilding only the provenance or SBOM can change the index digest while the
running service keeps its container. A changed application manifest triggers replacement.
For older container records without a platform manifest, DockAir compares the image's
root digest. If the tag was removed, an existing container with the same configuration
can keep running. A configuration change needs an
available replacement image. A failed pull or container creation leaves the old service available to retry.
There is a brief interruption for the changed service while DockAir switches containers.

The stock native check changed `REVISION` from `first` to `second`. Both responses arrived on the
same fixed loopback port. The sibling container and its volume data survived. A missing replacement
image left the original HTTP response available. Run this check with the release CLI built, the
Apple service running, and `python:3.12-alpine` cached.

```sh
DOCKAIR_TEST_COMPOSE_RECREATE=1 make test-native FILTER=nativeDockAirComposeImageOnlyConfigRecreation
```

After a partial failure, retry `up` or run `down` with the same project name and file. Use the old configuration for `down`
before renaming or removing services. It stops and removes the declared services in reverse dependency
order, then removes the project networks. Named volumes persist across ordinary `down` and subsequent
`up`. Add `-v` or `--volumes` to `down` to remove declared project volumes and unused anonymous disks
attached to the removed services. Rebuilding a service preserves an image-declared anonymous disk at
the same mount point when the new image still declares it. DockAir checks each
volume's project labels and verifies its creation token again when mounting or deleting it. Foreign
volumes and volumes being used by other containers are preserved. The CLI serializes Compose operations
sharing a gateway socket directory.

The multi-network example exercises a client that resolves HTTP services on two networks. The volume
example exercises health-dependent startup, a shared volume with a read-only reader and persistent data.

```sh
dockair compose -p multinetdemo -f examples/compose-multinet/compose.yaml up -d --wait
dockair compose -p multinetdemo -f examples/compose-multinet/compose.yaml down
dockair compose -p voldemo -f examples/compose-dockair/compose.yaml up -d --wait
dockair compose -p voldemo -f examples/compose-dockair/compose.yaml down
dockair compose -p voldemo -f examples/compose-dockair/compose.yaml down -v
```

On 2026-11-21 all three examples passed through the DockAir CLI on Apple
Container 1.7.1. Each native case verifies the full SDK inventory after cleanup.
Run them sequentially on an idle service with the example images cached.

```sh
DOCKAIR_TEST_COMPOSE_ENGINE=1 make test-native FILTER=nativeDockAirComposeDNSLifecycle
DOCKAIR_TEST_COMPOSE_ENGINE=1 make test-native FILTER=nativeDockAirComposeMultiNetworkLifecycle
DOCKAIR_TEST_COMPOSE_ENGINE=1 make test-native FILTER=nativeDockAirComposeNamedVolumeLifecycle
DOCKAIR_TEST_COMPOSE_ENGINE=1 make test-native FILTER=nativeDockAirComposeBindMounts
```

On 2026-11-22 the bind case passed on stock Apple Container 1.7.1
in 25.1 seconds. It exercised a read-only file, guest-to-host writes,
default and strict creation of missing bind sources, and a named volume
that persisted across down/up. The host output survived `down -v`, and
the final native inventory matched the baseline.

### Watch a local project

With the gateway running, start the [Watch example](../examples/compose-watch/README.md)
and its foreground watcher together. The example uses the stock Apple guest and a cached
`python:3.12-alpine` image. Use the same Docker socket for the port lookup.

```sh
dockair compose -p watchdemo -f examples/compose-watch/compose.yaml watch
# In another terminal
docker port watchdemo-app-1 8090/tcp
```

Open the printed address over HTTP. Edit `examples/compose-watch/watch/content/message.txt`
to change the application's inotify-backed snapshot. Its configuration is read at startup,
so changing `watch/config/config.json` uses `sync+restart`. Editing `watch/restart.txt`
triggers a separate restart, and editing `watch/hook.txt` runs a `sync+exec` command
that writes the new value and guest UID to `receipt.txt` in the HTTP response.

Ctrl-C stops the foreground watcher. To reattach to the running app, use
`dockair compose -p watchdemo -f examples/compose-watch/compose.yaml watch --no-up app`.
Use `down` with the same project name and file when finished. The
[Dockerfile example](../examples/compose-build/compose.yaml) also declares a `rebuild`
rule for its local build context.

Sync runs inside the service as its configured user. The image needs a POSIX
shell, `tar`, `mktemp`, `cat`, `mkdir`, `rmdir`, `rm`, `cp`, `chmod` and `mv`.
That user must be able to write to `/tmp` and create and replace entries in
the target directory. The Alpine example provides these tools through BusyBox.

Run the two native cases sequentially with Node.js 26, the Docker CLI and Compose
plugin, Apple Container running and `python:3.12-alpine` already cached.
Rebuild also needs the Docker Buildx plugin
and an existing Apple-managed builder. It writes to the shared build cache and
restores the builder to its prior running or stopped state.

```sh
make build
DOCKAIR_TEST_COMPOSE_ENGINE_WATCH=1 make test-native FILTER=nativeDockAirWatchSync
DOCKAIR_TEST_COMPOSE_ENGINE_WATCH=1 DOCKAIR_TEST_BUILD=1 make test-native FILTER=nativeDockAirWatchRebuild
```

On 2026-11-22, the sync case passed on stock Apple Container 1.7.1 in
**40.81 s**, including teardown. The app served its initial snapshot on
loopback after 2.95 s. By 4.11 s it had observed an edit, an atomic editor
save, a rename and a deletion while preserving an ignored guest file. The
command hook ran as UID 1000. Both restart actions changed the app's boot
token. After Ctrl-C, `watch --no-up app` delivered another edit to the same
running service, which continued serving HTTP after a second Ctrl-C.
The final release also passed a **42.29 s** repeat with an intentionally
failing command hook. A new file reached the guest and failed lint. Deleting
that file on the host removed its guest copy, ran the hook successfully and
preserved the app's boot token.

The Dockerfile Watch case passed in **37.71 s**. Removing a required `COPY`
source left the original container, image and port serving the original
content. Restoring the edited file triggered a new image and container on
the same watcher. The recovered service continued responding after Ctrl-C.
Both cases restored the native inventory of one stopped builder, one network,
zero volumes and 40 image references with their original digests. The same
fixture also passed through standard Docker Compose 5.8.0 in **38.65 s**,
including another edit after the private gateway was replaced.

### Build from a checkout

The [Dockerfile example](../examples/compose-build/compose.yaml) serves a file
baked into a Python image. DockAir calls Buildx through the private gateway
and loads the image into Apple Container. For `build: ./web` without an
explicit `image`, the generated tag is `<project>-web:latest`. The first
`up` builds a missing image. An ordinary repeat uses the local image.

```sh
dockair compose -p builddemo -f examples/compose-build/compose.yaml up -d --wait
docker port builddemo-web-1 8080/tcp
# Edit examples/compose-build/web/index.html, rebuild, then inspect the new port.
dockair compose -p builddemo -f examples/compose-build/compose.yaml up --build -d --wait
docker port builddemo-web-1 8080/tcp
dockair compose -p builddemo -f examples/compose-build/compose.yaml down
```

Use the same DockAir Docker context or socket for the two `docker port` calls.
Open the printed loopback address over HTTP. The published port can change
when a new image replaces the container. `dockair compose build` builds
images without starting services. To build only particular services, pass
their names, for example `dockair compose build web worker`. This selects
their Dockerfiles and skips runtime dependencies unless you name them too.
`up --no-build -d --wait` starts from an
available image. The Buildx plugin and Apple’s managed builder provide the
build path. A build updates the shared builder cache.

Local builds accept a Dockerfile path, build arguments, target, labels, tags,
`build.platforms`, `cache_from`, `cache_to`, `sbom`, `provenance`, shared-memory size, `pull`, `no_cache`, and build networking
set to `default` or `none`. A second service can use a tag listed in the first
service’s `build.tags` with `pull_policy: never`. DockAir builds the missing
local output before starting either service. Conflicting recipes for the same
tag are rejected before a build or pull. Build contexts must be local directories.

The native checkout test passed twice on stock Apple Container 1.7.1 on
2026-11-22, in **61.54 s** and **59.00 s**. The second run used the final
build-tag planning and volume inheritance changes. Every content check used
healthy HTTP on a published loopback port.

| Checkout operation | Observed result |
|---|---|
| First `up -d --wait` | Built the missing image and served the original file. |
| Ordinary `up` with a required `COPY` source removed | Kept the original container, image and port. |
| `up --build` with that file missing | Reported the missing file. The original service kept serving healthy HTTP. |
| Restore edited source and retry `up --build` | Replaced the image and container and served the edit. The next ordinary `up` reused both. |
| `down`, edit again, standalone `build`, remove the source, then `up --no-build` | The build created no workload. Startup served the third baked response. |

Run the test with Apple Container running, an existing managed builder, and
the `python:3.12-alpine` base image cached. The test restores a previously
stopped builder and removes its generated tag. This run restored all 40
image references and digests, the stopped builder, one network and zero volumes.

```sh
DOCKAIR_TEST_COMPOSE_ENGINE=1 DOCKAIR_TEST_BUILD=1 make test-native FILTER=nativeDockAirComposeBuildFromCheckout
```

#### Reuse a build cache from another worker

Use `cache_from` to import a previously exported cache and `cache_to` to
write an updated cache. For example, supply absolute host paths for the
existing cache and the new destination before running `dockair compose build app`.

```yaml
services:
  app:
    build:
      context: .
      cache_from:
        - "type=local,src=${CACHE_INPUT:?set CACHE_INPUT}"
      cache_to:
        - "type=local,dest=${CACHE_OUTPUT:?set CACHE_OUTPUT},mode=max"
```

Both lists accept multiple entries. A plain image reference selects a
registry cache. Buildx interprets the backend-specific attributes. A
native test transferred a cache between Apple's managed builder and a
separate worker in both directions, then executed the resulting images.
[Cross-worker cache verification](VERIFICATION.md#compose-cache-transfer-between-independent-workers)

#### Build one tag for arm64 and amd64

Set `build.platforms` to both Linux targets. A service's `platform` selects which
variant it runs. Services with different architectures can use the same local tag.
When a build lists platforms explicitly, it must include the service's platform.
[Compose build specification](https://docs.docker.com/reference/compose-file/build/#platforms)

```yaml
services:
  arm:
    image: my-app:dev
    platform: linux/arm64
    build:
      context: .
      platforms: [linux/amd64, linux/arm64]
      sbom: true
      provenance: mode=max
  intel:
    image: my-app:dev
    platform: linux/amd64
    pull_policy: never
```

Run `dockair compose build` and then `dockair compose up -d --no-build`.
`sbom: true` requests an SPDX software inventory for each architecture.
`provenance: mode=max` records the build steps. Omit either setting to use
the builder's default, or set it to `false` to disable that attestation.
[Inspect the saved reports](BUILDKIT.md#verify-an-sbom-for-each-platform)

A separate execution test on stock Apple Container 1.7.1 with Rosetta built a
single index, removed the Dockerfile and started both services from that tag.
Both programs exited successfully and reported the expected architecture.
The native inventory matched its starting state after teardown. The check can be repeated on an idle Apple runtime.

```sh
DOCKAIR_TEST_COMPOSE_MATRIX=1 make test-native FILTER=nativeDockAirComposeTwoPlatformBuild
```

## Standard Docker Compose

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
| Resource settings | Whole vCPUs and memory limits through `cpus` and `mem_limit` or `deploy.resources.limits.cpus` and `.memory`. `up` applies changed limits by recreating the affected service. |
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

Each managed network selected by a workload, including secondary attachments, adds a 256 MiB, one-vCPU DNS VM. Record updates take a few seconds. See [service DNS](SERVICE_DNS.md) for old-container migration, offline behavior and resolver limitations.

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

## DockAir Compose on upstream projects (2026-11-28)

On November 28, `dockair compose up -d --wait` ran every project of
[docker/awesome-compose](https://github.com/docker/awesome-compose/tree/30f4b7f)
at 30f4b7f and four upstream self-hosting stacks on stock Apple Container 1.7.1.
Each project ran on its own through a private gateway, followed by `down -v`.
n8n, Plausible and Authentik were verified earlier with both Compose clients,
with the adjustments listed in the next section's table: the Docker Hub n8n
image, an ext4 ClickHouse log volume and the opt-in ownership-aware guest. All
seven self-hosting stacks therefore have a DockAir Compose pass.

| Stack | Result | Setup |
| --- | --- | --- |
| Immich v3.4.1 | API ping `200` | `mem_limit: 3g` on `immich-server`. In the default 1 GiB VM the server stopped responding while it imported geodata |
| Paperless-ngx at 4610171 | `302` to login | Upstream requires a generated `PAPERLESS_SECRET_KEY` in `docker-compose.env` |
| Mattermost at 12bbeda, without nginx | Ping `200` | None |
| Supabase at e709326 | All services healthy; Kong answers `401` | None |

Of the 39 awesome-compose projects, 23 pass: angular, apache-php, django,
fastapi, flask, flask-redis, minecraft, nextcloud-postgres,
nextcloud-redis-mariadb, nginx-aspnet-mysql, nginx-flask-mongo, nginx-golang,
nginx-golang-mysql, portainer, postgresql-pgadmin, react-express-mongodb,
react-express-mysql, react-java-mysql, react-nginx, sparkjava, sparkjava-mysql,
traefik-golang and wordpress-mysql. Docker Compose 5.8.0 passed 23 of the 37
projects it ran on November 16, which excluded the two WasmEdge projects.
nextcloud-postgres failed once, when its database exited, and passed on its rerun.

Five projects are refused before any resource exists, each with its reason:
pihole-cloudflared-DoH (a static IPAM address), plex (host networking),
wireguard (sysctls) and the two WasmEdge projects (the `wasi/wasm` platform).

The other eleven fail inside the application or its image, and the container
logs show why:

- PostgreSQL 18, now `postgres:latest`, refuses the old
  `/var/lib/postgresql/data` mount: gitea-postgres, nginx-golang-postgres and
  spring-postgres.
- An image build step fails: `pip install` in nginx-wsgi-flask, `cargo fetch`
  in react-rust-postgres and `yarn global add` in vuejs.
- Newer software rejects the sample: Werkzeug 3 removed `url_quote`
  (nginx-flask-mysql), Prometheus 3 rejects Alertmanager API v1
  (prometheus-grafana), and the SQL Server image no longer has the
  `/opt/mssql-tools/bin/sqlcmd` its health check calls (aspnet-mssql).
- nginx-nodejs-redis sets `ignore-scripts` in `.npmrc`, so `npm start` exits 0
  without starting the server.
- In elasticsearch-logstash-kibana, Elasticsearch 7.16's JDK fails while
  reading memory information, and the macOS AirPlay Receiver holds Logstash's
  port 5000. DockAir now names that port in the start error.
[Sweep record](VERIFICATION.md#compose-upstream-project-sweep)

## Real-world stacks (2026-11-16)

The initial November 16 sweep and subsequent checks cover seven upstream self-hosting Compose projects. Each check used HTTP to probe the running application. The table includes the configuration changes used for each result.

| Stack | Result | Notes |
| --- | --- | --- |
| Immich v3.4.1 (server, machine learning, Valkey, Postgres) | Passes, API `200` | Postgres data on a bind mount uses an ext4 disk in the folder |
| Paperless-ngx at 4610171 (Postgres, Valkey, Gotenberg, Tika) | Passes, `302` to login | Valkey's volume at its `WORKDIR` uses ext4 |
| Mattermost at 12bbeda (without nginx) | Passes, ping `200` | `no-new-privileges` accepted with a warning; app folders get the image's owner |
| Supabase at e709326 (11 services) | Passes, all healthy | `:Z` binds; the database bind found through `PGDATA` |
| Plausible CE at ec6c4da | Passes on stock with an ext4 log volume | ClickHouse needs Linux ownership on `/var/log/clickhouse-server`. With the volume override below, the application stored a pageview and retained it across recreation. [Plausible qualification](VERIFICATION.md#plausible-analytics-on-stock-apple-container) |
| Authentik 2026.8.5 | Passes with the opt-in ownership guest | On stock VirtioFS the worker restarts when `chown` fails on `./data` and `./certs`. With the ownership-aware guest both Compose clients started all three healthy services and preserved a private file across fresh VMs. [Reproduction](VERIFICATION.md#authentik-and-linux-ownership-across-two-vms) |
| n8n 2.47.4 at 1f1d745 | Docker Compose 5.8.0 and DockAir Compose pass on stock with the Docker Hub image | Each client executed a webhook on the external JavaScript runner before and after recreating all three containers with the two upstream named volumes |

On a VirtioFS share (a bind mount or a host-directory volume), `chown` and `chmod` on the share's root return `EPERM`. Inside it, `chmod` works, `chown` succeeds without effect, and files show as `0:0`. One Paperless run failed `db` name resolution for its whole wait after earlier stacks had come and gone; it passed on every later run, including alone, and is not reproduced.

For a fresh Plausible project, add this to `compose.override.yml` before
the first `up`. Keep the upstream ClickHouse and Plausible `nofile` limits.
The native check also published the app on a loopback port. For an existing
project, changing the volume declaration requires migrating its contents
to a new volume. [Linux volume selection](LINUX_VOLUMES.md)

```yaml
volumes:
  event-logs:
    driver_opts:
      type: ext4
```

The n8n PostgreSQL example pins n8n 2.47.4. Its upstream image reference is
`docker.n8n.io/n8nio/n8n:2.47.4`. Apple Container rejects the registry's
cross-domain token challenge, and DockAir returned HTTP 502 when inspecting
that reference. Both native runs explicitly selected
`docker.io/n8nio/n8n:2.47.4`. The Docker Hub index digest was
`sha256:56a3f0d56c2888b53ca7d89de4aa3de702888f33667c96a1f1d7118548f979e9`.
[Pinned upstream Compose file](https://github.com/n8n-io/n8n-hosting/blob/1f1d7452db790fdec1e6e8e941d4f01f4341e4bd/docker-compose/withPostgres/docker-compose.yml)

To run that image with the upstream project, put this in
`docker-compose.override.yml` beside its `docker-compose.yml`. Set distinct
database administrator and application roles, their passwords and a runner
token in the project's `.env` before the first start.

```yaml
services:
  n8n:
    image: docker.io/n8nio/n8n:2.47.4
```

Docker Compose 5.8.0 and DockAir Compose each started the stack twice, with
`down` between starts. Both kept `links: [postgres]`, the PostgreSQL health
dependency and the upstream named volumes `db_storage` and `n8n_storage`.
In each run, n8n and its external runner resolved `postgres`, and only n8n
resolved the link alias `postgres-1`. Each client executed the published
webhook on the external JavaScript runner before and after recreation. Across
the three fresh containers, the owner session still had access to the same
published workflow, and the generated encryption key kept its fingerprint.
[Native verifier](../examples/compose-migration/verify-n8n.py)

To reproduce from the DockAir checkout, build `bin/dockair` and place the
pinned upstream checkout at `../n8n-hosting`. Cache the Linux ARM64 versions
of `docker.io/n8nio/n8n:2.47.4`, `n8nio/runners:2.47.4` and `postgres:18`.

```sh
n8n_source=../n8n-hosting/docker-compose/withPostgres
python3 examples/compose-migration/verify-n8n.py --source "$n8n_source" --registry docker-hub --client docker &&
  python3 examples/compose-migration/verify-n8n.py --source "$n8n_source" --registry docker-hub --client dockair
```

For Authentik, build and select the ownership-aware init image for a dedicated
gateway. Create the database password and secret key in the upstream
`.env` as usual. Keep the standard `./data`, `./certs` and
`./custom-templates` directory binds. Run `dockair compose up -d --wait --wait-timeout 240`
or use Docker Compose on the same gateway. The tested
project restricted both published ports to Mac loopback and gave its worker
access to its own gateway socket.
[Guest setup](../guest/README.md#linux-ownership-on-shared-mac-directories) · [Upstream installation](https://docs.goauthentik.io/install-config/install/docker-compose)

## Outside this matrix

Live network changes, Swarm deployment options and arbitrary existing Compose stacks remain outside this matrix. The custom Compose client supports [network priorities at creation](#network-priorities-and-fixed-mac-addresses). `docker update` has the bounded contract described in [compatibility](COMPATIBILITY.md). Additional Buildx operations have their own [build matrix](BUILDKIT.md).

## Nginx, Python, PostgreSQL and Redis

The [Opossum example](../examples/compose-opossum/README.md) also runs directly with `dockair compose up -d --wait`. Only Nginx publishes a loopback port. The API answers `/health` after authenticating to PostgreSQL and receiving a Redis ping reply. The stock DockAir test recreates all four containers and reads back a PostgreSQL row and a Redis counter written before teardown. Run it with cached images and a signed release binary.

```sh
DOCKAIR_TEST_COMPOSE_OPOSSUM=1 make test-native FILTER=nativeDockAirComposeOpossum
```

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

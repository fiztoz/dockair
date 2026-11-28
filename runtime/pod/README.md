# Compose services in LinuxPods

By default, the opt-in `dockair compose pod` commands run a pair of Linux/ARM64 services that use `network_mode: service:…` on one Apple Silicon VM. The detached supervisor owns the VM, so exiting the CLI leaves its services running. Each member has its own writable root and a separate PID namespace. Members can connect to each other over loopback. The pod supports host directory binds and persistent named volumes. It has no external interface or published ports.

Use `up` to start a project, `status` to inspect its members, `exec` for noninteractive commands, and `logs` to read recent output. `down` retains named volumes. `down --volumes` removes them. The default Docker gateway uses stock Apple Container. [PostgreSQL and Python example](../../examples/compose-pod/README.md)

## Docker Engine lifecycle for one Compose project

An ordinary `docker compose up -d` or `devcontainer up` can create and
start the project. Start the gateway in a separate `DOCKAIR_HOME` with
`DOCKAIR_ENGINE_POD_PROJECT` set to the client's exact
`COMPOSE_PROJECT_NAME`. Use that home's Unix socket in `DOCKER_HOST`.
The usual Docker context and default DockAir gateway can keep serving
other workloads. External volumes remain available after `down --volumes`; the VS Code cold-open check exercised its external cache. [Compose setup](../../docs/COMPOSE.md#start-a-shared-network-namespace-with-docker-compose) · [Dev Containers setup](../../docs/DEVCONTAINERS.md#cold-start-the-official-postgresql-template)

Install the optional pod bundle using [installation](../../docs/INSTALLATION.md#opt-in-to-linuxpod-from-an-installed-command). Run the following from the checkout and keep `DOCKAIR_HOME` on the **same APFS volume as the stock image snapshots** for create-time cloning.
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
docker compose up --pull never -d
docker compose ps
docker compose down
dockair stop
```

Keep the database password for subsequent runs with the same named volume.
Each fresh namespace-owner VM on the project-selected Engine gateway defaults
to two CPUs and 2048 MiB of guest RAM. Services sharing that namespace draw
from the same allocation, including the VS Code server, its extensions and
PostgreSQL. An existing VM keeps its boot allocation across gateway upgrades.
To use the new default for an older VM, run `docker compose down` and bring
the project up again with its named volumes retained.
This path requires a running Apple Container service, Python 3, the stock cached ARM64 kernel and vminit, local Linux/ARM64 service images, and the installed pod bundle. The bundle needs no Swift or Go compilers at runtime. Docker create checks the local
Linux/ARM64 image descriptor and pins a private image root for that
container ID. Pinning and inspection can happen before any service starts.

The first container start prepares the group with entrypoints deferred.
Start and stop then control each member separately. IDs, running processes,
and port allocations survive a gateway restart using the same project and
data directory. Stop/start reuses the VM. The final container removal
shuts it down. Named volume disks survive `docker compose down` and a new
VM. Use `docker compose down --volumes` to discard the project data.

Use one instance per service, up to 32 services. Each network namespace
owner can join one to four project-owned IPv4 bridges, and owns its TCP
publications. A follower shares the owner's loopback. Directory binds and
local ext4 volumes are supported. A project can also use an existing Docker
directory volume from the same gateway home with `external: true`. Services
can mount that directory read-write or read-only independently, and Compose
preserves it on `down --volumes`. Mount each project-owned ext4 volume in a
single owner VM. A running owner prepared by the current bundle can accept
another follower without restarting existing members. The new service can use
its image alone or reuse a directory share already available to that VM with
the same access or read-only access. Removing that follower releases its
private root. An independent service can bring its own VM, host directory
and dedicated volume onto an existing project network during `compose up`.
Its aliases appear in the other VMs on that network. Removing the service
stops its VM, closes its published ports and releases the volume for reuse.
For an independent service, change its attachments to existing project
networks with `docker compose up -d --no-deps SERVICE`. The old VM shuts
down and a fresh VM attaches to the requested bridges. Other VMs stay up.
A bridge retains its Docker network ID while it has no endpoints. If other
services share the owner's namespace, use a project-wide `docker compose up -d`.
Compose recreates the group and rebinds its followers to the new owner ID.
An unselected running follower prevents a targeted provider update.
On a project started with this version, you can replace a service that
shares another service's network namespace. Keep its namespace owner and
each existing mount's source, destination and access mode. To add a new host
directory to the replacement, declare a bind at a new destination. For example, after
changing the app image or environment, run
`docker compose up -d --no-deps --force-recreate app`. Compose gives
the app a new Docker ID and writable root. PostgreSQL keeps its process,
VM and data volume. The bundle includes the guest helper. Mounts under `/dev`, `/proc` or `/sys` in a shared namespace
group require a full project teardown before replacement.
The selected Engine project runs Docker health checks inside each service.
Use `docker inspect --format '{{json .State.Health}}' CONTAINER` to read the
status, exit codes and probe output. A Go workspace can request
`cap_add: [SYS_PTRACE]` and `security_opt: [seccomp=unconfined]` for its
debugger. The database in the same VM keeps its own capability set.
Scaling, one-off runs, UDP publication and external networks are outside this
Engine mode. To replace a provider while its follower stays running, use the
explicit two-service pod command's live replacement option below.
[Tested network, storage and client behavior](../../docs/VERIFICATION.md#cold-starts-through-docker-compose-and-dev-containers)

## Project networking

Start the project and look up the host port for a service that publishes TCP port 80.

```sh
dockair compose -p myproject -f compose.yaml pod up --project-networking
dockair compose -p myproject -f compose.yaml pod port web 80
dockair compose -p myproject -f compose.yaml pod down
```

Prepare the Linux/ARM64 images locally first. The bundle includes its guest DNS helper; source builds require Go 1.22 or later. The detached supervisor starts one VM per network namespace owner. A service using `network_mode: service:NAME` shares that owner's namespace and loopback. Services on a common project network can resolve each other's names and configured aliases. Published TCP ports bind to the specified IPv4 host address, defaulting to `0.0.0.0`. The port command also works for automatically allocated ports. A DockAir gateway using the same data directory exposes these containers and networks to Docker and Compose. [Four-service verification](../../docs/VERIFICATION.md#four-service-compose-project-networking)

This mode supports 1–32 active services and one to four project-owned bridge networks per namespace owner. The owner declares the network attachments and port bindings for its shared namespace. Each service can publish a target once. External and internal-only networks, IPv6, UDP publication and dependency conditions other than required `service_started` are outside this mode's scope. Each owner VM defaults to two CPUs and 1024 MiB, adjustable with `pod up --cpus` and `--memory-mib`. Bring the project down before switching modes.

A network's explicit Compose `name` must be available in the DockAir data directory. A running or starting pod and a stored DockAir network record both reserve their names. Startup also checks the names reported by the stock Apple service when it is available. Independently managed Apple clients can create resources after this check.

With a source checkout, the startup command builds a matching supervisor and guest DNS helper.
If you supply `--supervisor`, build that executable from the same checkout.
If the supervisor exits during startup, the CLI prints the location of
the project's `last-start.log`.

## Live provider replacement for a two-service pod

To allow a database provider image to be replaced while the editor stays running, start the pod initially with `dockair compose pod up --live-replacement`. The bundle includes the manager; source builds require Go 1.22 or later. After changing the provider image, run ordinary `dockair compose pod up` to replace it with a fresh image root while retaining its data volume. The provider must keep the same mount layout. Changes to the editor, mounts, kernel or VM resources require a pod down and up. A pod initially started without the option cannot gain live replacement until it is brought down and started with the option.

The supervisor waits for the previous provider to exit before starting the new process on its volume. If the new process fails during startup, the supervisor attempts to restart the previous one. Writes to the shared data volume persist across that recovery. The verified PostgreSQL update stayed within major version 17. [Live upgrade and rollback verification](../../docs/VERIFICATION.md#upgrade-postgresql-while-editing-in-vs-code)

Point Docker at a DockAir gateway that uses the pod's data directory. Docker and Compose can list the two members, inspect them, read recent logs and execute commands with streamed stdin, stdout, stderr and a terminal. A new pod generation gives both members new Docker IDs. A live provider update changes only the provider ID. On upgrade, repeating `pod up` with the same configuration adds discovery metadata to a live pod. A supervisor from before streaming support needs a full pod down and up to serve interactive exec. [Docker API behavior](../../docs/COMPATIBILITY.md#docker-discovery-and-logs-for-compose-pods)

The supervisor builds against a private copy of the pinned Containerization SDK 0.54.0. Its extension to `LinuxPod` remounts an exited member's original writable disk before starting its replacement process. A database crash can therefore restart that member while keeping the running editor and its filesystem intact. The stock Apple installation uses its own SDK.

After preparing the example images and building DockAir, run the full example acceptance check from the repository root.

```sh
python3 runtime/pod/verify-compose.py
```

## Standalone network probe

This standalone development probe boots one Apple LinuxPod with two services. Each service gets a writable ext4 root and a separate Linux PID and mount namespace. Both run on the same kernel and exchange a challenge over pod loopback using HTTP and UDP. The pod has one virtual CPU, 512 MiB of configured RAM and no external network interface. DockAir's shipped runtime continues to give each container its own VM.

## Prerequisites

Use an Apple Silicon Mac running macOS 26 or later with Swift 6.2 or later, Python 3, and stock Apple Container 1.7.1. The selected developer tools must include the macOS 26 or later SDK and permit SwiftPM to sandbox its package manifests. The macOS Command Line Tools worked on the verification host. To select a full Xcode installation for one command, prefix it with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.

The isolated Swift package pins Apple's Containerization SDK 0.54.0. SwiftPM may download dependencies on the first build. The probe signs a private copy of its executable with the macOS virtualization entitlement.

For `dockair compose pod up`, the stock store needs a default ARM64 kernel, the matching vminit image, and the local Linux/ARM64 service images. When an image's snapshot is missing, the CLI checks the local image content and asks the running Apple service to unpack the selected manifest. Subsequent starts reuse the snapshot. A custom store or standalone host invocation still needs prepared snapshots. [First-start verification](../../docs/VERIFICATION.md#first-pod-start-from-a-local-image)

The standalone network probe below reads pre-existing ext4 snapshots for vminit and `docker.io/library/python:3.12-alpine`. A normal stock run of that Python image prepares them. Each probe run clones the disks on APFS and mounts the init clone read-only. If the checkout lives on a different volume, pass `--evidence-dir` pointing to a directory on the stock store's APFS volume.

## Run the standalone probe

From the repository root, build, verify signing and check the local inputs with this command.

~~~sh
python3 runtime/pod/verify.py check
~~~

Boot a fresh pod and retain its kernel log, input identities and JSON result with this command.

~~~sh
python3 runtime/pod/verify.py run
~~~

The command prints the evidence directory under `.build/dockair-pod/`. Pass `--expect-inputs path/to/inputs.json` on a later run to require the same SDK revision, image manifests and kernel. Use `--store` for a nonstandard stock store location.

`vm_boot_ms` measures the time from the SDK call to create the pod until that call returns. `tcp_udp_readiness_and_client_exit_ms` uses the same start and ends when the client has received both responses and exited. These measurements exclude the Swift build, image preparation and disk cloning. The result includes the shared boot ID and network namespace, the two PID and mount namespaces, a check that each service's private file is invisible to the other, and disk cleanup after VM shutdown. The supervisor limits the native probe to 75 seconds.

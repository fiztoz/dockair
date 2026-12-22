# Dev Containers on DockAir

This checkout targets Apple Container 1.8.x. The published DockAir 0.21.0 release targets 1.7.x. On November 22, 2026, VS Code 1.147.0 and Dev Containers 0.469.0 opened a Python/PostgreSQL Compose workspace on stock Apple Container 1.7.1. Separate sessions verified editor saves, Git staging, Prettier formatting, non-root tasks, HTTP forwarding and a Node.js debugger attachment across a gateway restart. Dev Containers CLI 0.89.0 requests `cached` for its default macOS workspace bind. Stock VirtioFS can briefly show an old name after an atomic host rename. [Compose editor checks](#compose-workspace-in-vs-code) · [Workspace consistency](#workspace-consistency-on-stock-apple-container)

On November 16, VS Code 1.146.0 and Dev Containers 0.473.0 passed the five-stage manual editor check on a 2 GiB stock guest with ordinary timer settings. A separate 512 MiB stock run used the timer workaround and recorded 37 clean saves and two gateway outages in 15 minutes 17 seconds. All-day reliability remains unverified. [Manual editor checks](#vs-code-staged-editor-verification) · [API soak](#automated-api-recovery-check)

The earlier DockAir 0.19 checks used Apple Container 1.3.1, Dev Containers CLI 0.89.0, Node 26.2.0 and Alpine 3.22. They covered image startup, Dockerfile builds with a local v2 Feature, official registry templates, a digest-locked `common-utils` Feature and a Compose-built Python/PostgreSQL workspace. VS Code 1.140.0 tests on the patched 0.42.0 guest recorded pending saves and extension-host timeouts on some longer or repeated runs. The investigation traced a guest I/O deadlock and a separate covered-window timer delay. The stock guests in Apple Container 1.6.0 and 1.7.1 passed the duplex stream regression and native Dev Containers tests. [Historical editor runs](#vs-code-staged-editor-verification) · [Duplex stream regression](#large-duplex-exec-regression)

## devcontainer.json property support

Dev Containers CLI 0.89.0, which VS Code's extension also uses, turns `devcontainer.json`
into `docker`, `docker buildx` and `docker compose` commands. DockAir decides every request
those commands send the same way it decides one from any Docker client, and names the reason
when it refuses a setting. Every property in the specification's schema is listed below.
The [property verifier](../examples/devcontainers/verify-properties.mjs) sets them in one
image config, one Dockerfile config with a Feature, one Compose config and one amd64-only
image, then checks each effect inside the container.
[Native result](VERIFICATION.md#dev-containers-property-matrix)

| Property | On DockAir |
| --- | --- |
| `image` | Pulled preferring linux/arm64; an amd64-only image runs under Rosetta |
| `build.dockerfile`, `build.context`, `build.target`, `build.args`, `build.options`, `build.cacheFrom`, legacy `dockerFile`/`context` | Built by Apple's BuildKit through Buildx, including `# syntax=` frontends |
| `features`, `overrideFeatureInstallOrder` | Installed in the generated image build; a Feature's `containerEnv`, `capAdd`, `securityOpt`, `init`, `privileged`, `entrypoint`, `mounts` and lifecycle commands apply. On Apple Silicon, as with Docker, a Feature needs a base image with an arm64 variant |
| `dockerComposeFile`, `service`, `runServices`, `workspaceFolder`, `overrideCommand`, `shutdownAction` | Applied through Docker Compose, including Features built through Bake. Services that share a network namespace (`network_mode: service:db`) need the [pod gateway](#cold-start-the-official-postgresql-template) |
| `containerEnv`, `remoteEnv`, `containerUser`, `remoteUser`, `userEnvProbe`, `updateRemoteUserUID` | Applied; `${localEnv:…}`, `${containerEnv:…}`, `${localWorkspaceFolder…}`, `${containerWorkspaceFolder}` and `${devcontainerId}` substitute as specified |
| `mounts`, `workspaceMount` | Bind (including read-only), named volume and tmpfs mounts. Volume names may be up to 255 characters, as with Moby, so `${devcontainerId}` names fit. A new named volume becomes a Linux ext4 disk at an image-declared path or at `/var/lib/docker`, and otherwise a shared host directory that keeps no Linux owners; [create it with `--opt type=ext4`](LINUX_VOLUMES.md) when a non-root user must own its files. A bind's `consistency=consistent` is refused: stock VirtioFS cannot provide it |
| `runArgs` | Each flag is decided as `docker run` would be. See [compatibility](COMPATIBILITY.md) for `--network`, `--add-host`, `--env-file`, `--shm-size`, `--hostname`, `--memory`, `--cpus` and labels. Refused with a reason: `--device`, `--gpus`, `--network=host` or `container:…`, user namespace modes other than `host`, and 32-bit `--platform=linux/386` |
| `appPort` | Published on the Mac. macOS's AirPlay Receiver holds ports 5000 and 7000 |
| `init`, `privileged`, `capAdd`, `securityOpt` | `privileged` grants every capability inside the container's own VM and, as with Docker, a writable `/proc/sys`. `seccomp=unconfined` and `apparmor=unconfined` restate the stock guest, which runs no seccomp filter and has no AppArmor; custom profiles are refused |
| `initializeCommand`, `onCreateCommand`, `updateContentCommand`, `postCreateCommand`, `postStartCommand`, `postAttachCommand`, `waitFor` | String, array and parallel object forms run as the CLI schedules them. `postStartCommand` reruns after a restart because Docker inspect reports the new start time |
| `hostRequirements` | Without `--memory` or `--cpus`, a Dev Container's VM gets at least 4 GiB instead of Apple's 1 GiB default, and more when `memory` or `cpus` ask, never below the configured default and never above the Mac, with a create warning. Apple adds one vCPU of overhead to each VM. `storage` is not enforced. Apple VMs have no GPUs, so `gpu` is skipped as the CLI does for an engine without GPU runtimes, and `--gpu-availability all` is refused |
| `forwardPorts`, `portsAttributes`, `otherPortsAttributes`, `customizations`, `secrets`, `name`, `$schema` | Used by the editor or CLI only; DockAir keeps them in the `devcontainer.metadata` label |

## Official templates

Between November 29 and December 2, 2026, the 40 templates in
[devcontainers/templates](https://github.com/devcontainers/templates) at
21724ab ran through DockAir the way that repository's own CI tests them. Each
template's option defaults were substituted and its `test/<id>` folder was copied
in. Then `devcontainer up --id-label` ran, and the template's own `test.sh` ran
through `devcontainer exec`. Dev Containers CLI 0.89.0 used a private gateway on
stock Apple Container 1.7.1. 37 templates have arm64 images, so they can run on
Apple Silicon. **35 passed with unchanged template files**. The two remaining
templates also passed their upstream tests after correcting the PostgreSQL
volume target in a fresh project. The Conda runs used ARM64 base images
preloaded under their original Microsoft tags.

| Result | Templates |
| --- | --- |
| Pass on a stock gateway | 28: `alpine`, `anaconda`, `debian`, `ubuntu`, `markdown`, `python`, `miniconda`, `ruby`, `php`, `javascript-node`, `typescript-node`, `java`, `dotnet`, `dotnet-fsharp`, `go`, `rust`, `cpp`, `jekyll`, `docker-in-docker`, `docker-outside-of-docker`, `docker-outside-of-docker-compose`, `docker-existing-dockerfile`, `docker-existing-docker-compose`, `kubernetes-helm`, `kubernetes-helm-minikube`, `javascript-node-postgres`, `java-postgres`, `ruby-rails-postgres` |
| Pass on a [pod gateway](#cold-start-the-official-postgresql-template) | 7: `postgres`, `go-postgres`, `rust-postgres`, `dotnet-postgres`, `cpp-mariadb`, `php-mariadb`, `javascript-node-mongo` |
| Pass on a pod gateway with the project volume change | 2: `miniconda-postgres`, `anaconda-postgres`. Both queried PostgreSQL and generated a plot. [Apply the change](#run-a-generated-conda-project) · [Native results](VERIFICATION.md#conda-follow-up-on-december-2) |
| Not runnable on Apple Silicon | `powershell` and `universal` use amd64-only images: a Feature build on top of `powershell` needs an arm64 base, as with Docker, and `universal` is an amd64-only image of more than 10 GB. `dotnet-mssql` runs SQL Server, an amd64-only image, and shares its network namespace, which needs the arm64-only pod gateway |

Ten Compose templates put the editor in the database's network namespace
(`network_mode: service:db`). They ran on a gateway started with
`DOCKAIR_ENGINE_POD_PROJECT` and the same `COMPOSE_PROJECT_NAME`. A stock gateway
refuses them, and its error names that setting. `docker-existing-dockerfile` and
`docker-existing-docker-compose` extend a project's own Dockerfile or Compose
file, so upstream CI skips them. Here each got a minimal project based on
`mcr.microsoft.com/devcontainers/base:bookworm`.

The sweep found these DockAir gaps, all now fixed:

- **Go, Rust and C++ images and Features:** they request `seccomp=unconfined`.
- **docker-in-docker and kubernetes-helm-minikube:**
  - their Feature volume names are longer than 63 characters;
  - the inner Docker needs ext4 storage at `/var/lib/docker` and a writable `/proc/sys`.
- **kubernetes-helm-minikube and typescript-node:** minikube and `yarn` needed more than Apple's default 1 GiB. Dev Containers now get at least 4 GiB.
- **BuildKit session control-frame rate limit (`only one connection allowed`):** NIOHTTP2's `controlFrameRateLimit` closed busy local BuildKit links; raised to 8192/ms in `25d230c`.
- **BuildKit stream reset rate limit (`dotnet-postgres` `failed to copy: the connection is draining`):** parallel `Content/Read` streams over a local 20-layer `oci-layout://` base exceeded NIOHTTP2's default 200 `RST_STREAM` frames per 30 s (`ExcessiveRSTFrames`). Raising `streamResetFrameRateLimit` to 8192/ms (`dbadee9`) passed `dotnet-postgres` end-to-end (`up` + `test.sh`).
- **Large (>2 GiB) OCI layer export (`anaconda` `EINVAL`):** `extractBuild` passed full mapped slices to a single `FileHandle.write`, hitting macOS `write(2)`'s `INT_MAX` cap. Writing in 16 MiB chunks (`61f80bf`) passed a live 2160 MiB single-layer build, load and container run.
- **Nested pod mounts (`miniconda-postgres` and `anaconda-postgres`):** Engine-managed pods rejected parent/child mount destinations instead of sorting parent mounts first. Relaxing the check to exact duplicates and sorting shallowest-first (`5aa22e1`) passed live nested ext4 pod mount verification.

[Template results](VERIFICATION.md#official-dev-container-templates)

### Run a generated Conda project

For a newly generated `anaconda-postgres` or `miniconda-postgres` project using
the official Postgres 18 or later image, mount the parent data directory in
`.devcontainer/docker-compose.yml` before the first start.

```diff
-      - postgres-data:/var/lib/postgresql/data
+      - postgres-data:/var/lib/postgresql
```

This change applies to a fresh volume. For an existing database, back up the
cluster and follow the upgrade procedure for its major version. Both templates
share the database network namespace and need the pod gateway.
[Postgres image data layout](https://github.com/docker-library/docs/blob/master/postgres/README.md#pgdata) ·
[Pod gateway setup](#cold-start-the-official-postgresql-template)

To apply the same change to both template sources before generating projects,
run this from the DockAir checkout, substituting the path to the upstream
`devcontainers/templates` checkout at `21724ab`.

```sh
git -C /path/to/templates apply "$PWD/examples/devcontainers/conda-postgres-volume.patch"
```

If Apple Container cancels a Microsoft registry download, start the Apple
Container service and run the matching command from the DockAir checkout with
ORAS 1.4 installed. The helper downloads the public ARM64 base over HTTP/1.1,
preserves the registry index digest and loads it under the template's original
image name. Standalone `anaconda` uses the same Anaconda base.

```sh
python3 examples/devcontainers/seed-conda-image.py anaconda
# or
python3 examples/devcontainers/seed-conda-image.py miniconda
```

## Image-based workflow

The [configuration](../examples/devcontainers/.devcontainer/devcontainer.json) uses the existing Alpine image, root, a 256 MiB memory limit, one vCPU, and no environment probe or UID update. The [native scenario](../examples/devcontainers/verify.mjs) runs against a private DockAir gateway and a temporary workspace copied from the example.

| Operation | Evidence |
| --- | --- |
| Runtime selection | Docker reports `DockAir on macOS` before any mutations; isolated socket and Docker configuration |
| Startup | `devcontainer up` succeeds with the CLI's default workspace bind, including `consistency=cached` |
| Workspace | Guest reads a host file and a later host edit; host reads a guest-created file |
| Environment | Exec sees both `containerEnv` and `remoteEnv` |
| Lifecycle | `postCreateCommand` runs once; `postStartCommand` runs on initial startup and after an actual restart |
| Existing container | Repeated `up` reuses the running container without repeating those lifecycle commands |
| Exec | Exact stdout, stderr delivery and exit status 7 |
| Restart | `docker stop` followed by `up` reuses the same ID and preserves workspace content |
| Cleanup | Explicit `docker rm --force --volumes`, followed by an empty gateway resource store |

The native harness also removes its own recorded containers when setup fails before returning an ID. It removes build image tags whose repository matches the unique workspace hash, including partial failures. It does not change the user's gateway, context or default builder. Pulled base images and BuildKit cache remain.

### Workspace consistency on stock Apple Container

Dev Containers CLI 0.89.0 requests `cached` for its generated macOS workspace
bind. Both its default and `devcontainer up --workspace-mount-consistency delegated`
work on Apple Container 1.7.1. Docker also accepts an omitted hint, the two
cache-permitting values in `--mount`, and `-v "$PWD:/workspace:ro,delegated"`.
These use stock VirtioFS. Docker inspect preserves the requested hint and the
workspace's actual read/write setting.

For an opt-in Compose workspace, use a long-form bind with
`consistency: delegated` and `bind: {create_host_path: false}` on an existing
directory. Docker Compose 5.8.0 then sends the consistency hint to the
gateway. The Dev Containers CLI read and wrote the checkout on this path.
[Opt-in workspace verification](VERIFICATION.md#delegated-workspace-binds-in-a-compose-dev-container)

Host edits can take time to reach a running Linux process. In a signed native
run across the Docker and Dev Containers forms, an in-place host overwrite
was visible on the first guest read. After macOS atomically replaced a file
or renamed a previously read file, every first guest check saw a stale view.
The correct names and bytes appeared after **0.91–1.21 seconds** on this Mac,
including the time to launch each client probe. Guest writes, rename after
`sync`, and unlink were visible on the first host check. A read-only share
denied create, append, rename and unlink even when the guest process ran as root.
Workflows that need immediate visibility should account for this delay.

DockAir returns HTTP 501 before creating a container for explicit
`consistency=consistent`, `consistency=default`, or the Dev Containers CLI's
`--workspace-mount-consistency consistent`. In a comparison build that
passed `consistent` through to stock VirtioFS, Docker still observed stale
names for 1.17 seconds after a host rename. Dev Containers observed them for
1.24 seconds. Stock Apple's macOS sharing API exposes the host URL and
read-only flag, with no per-directory cache policy.

Apple Container 1.7.1 mounts one VirtioFS filesystem at `/run/virtiofs` with
an empty option list. Each workspace is a bind mount of a directory on that
filesystem, so its flags cannot change how long the guest caches a filename
after a host rename. This Mac’s stock Kata `6.18.56-208-debug` kernel has
FUSE and virtio-9p enabled, with the NFS client and 9p socket transport
disabled. [Guest mount](https://github.com/apple/containerization/blob/baf212e5a8e432e539beee325050aa26443a154d/Sources/Containerization/LinuxContainer.swift#L849-L856) · [Workspace bind](https://github.com/apple/containerization/blob/baf212e5a8e432e539beee325050aa26443a154d/Sources/Containerization/LinuxContainer.swift#L939-L947)

The opt-in ownership guest already requests zero FUSE timeouts for entries,
attributes and negative lookups. Its directory lookups still read the
underlying VirtioFS share and inherit its cached view. The optional file
mirror applies host changes asynchronously in one direction. Immediate
bidirectional binds would require a filesystem path that can validate a
lookup against the Mac and acknowledge a write to the same backing tree.
[Ownership mount](../guest/ownership/main_linux.go) · [Lookup implementation](../guest/ownership/node_linux.go) · [File mirror](../guest/README.md)

Two guest paths can mount the same directory or regular file with different
access modes. The writable path updated the host and the read-only path
rejected writes in both declaration orders. Two files in the same host
directory also preserved their individual access modes.

A Dev Container can bind a read-only workspace at one path and bind its
immediate README file at a second, writable path. Dev Containers CLI 0.89.0
verified that writing through the file mount updated the host README while
writes through the workspace path to the README or a sibling file failed.
The eight Docker cases covered all four read-only/writable combinations in
both declaration orders. All nine guests retained their contents and access
modes after restart. In each guest, a file placed beside the workspace
directory and the VM's VirtioFS staging path were both inaccessible.

Run the native check with the installed example dependencies, a cached
`alpine:3.22`, and a started Apple service. The fixture checks Linux mount
flags and host-visible contents in fresh temporary workspaces. [Workspace verifier](../examples/devcontainers/verify-workspace-consistency.mjs)

```sh
DOCKAIR_TEST_WORKSPACE_CONSISTENCY=1 make test-native FILTER=nativeDevContainersWorkspaceConsistency
DOCKAIR_TEST_WORKSPACE_BINDS=1 make test-native FILTER=nativeDevContainersWorkspaceAndFileBinds
```

### Keep the Git checkout on a Linux volume

When the editor, compiler and file watcher all run in the Dev Container,
they can share a single ext4 checkout. Select the DockAir Docker context
and create a named disk once.

```sh
docker volume create --opt type=ext4 --opt size=4G myproject-src
```

Put these settings in the launch folder's `.devcontainer/devcontainer.json`.

```json
{
  "image": "mcr.microsoft.com/devcontainers/base:alpine3.22",
  "remoteUser": "vscode",
  "updateRemoteUserUID": false,
  "workspaceMount": "type=volume,source=myproject-src,target=/workspaces/project",
  "workspaceFolder": "/workspaces/project",
  "postCreateCommand": "sudo -n chown \"$(id -u):$(id -g)\" /workspaces/project"
}
```

Open the folder in its Dev Container and clone the repository into the
empty workspace with `git clone <repository-url> .`. Edit and commit from
the container. The checkout and uncommitted work live on the named disk.
Recreating the container reattaches that disk. Each ext4 disk supports
one running container at a time. [Linux volume usage](LINUX_VOLUMES.md)

Dev Containers CLI 0.89.0 cloned an offline Git bundle as `vscode`.
A second Linux process saw the new filename on its first read after a
rename. Recreating the container preserved the Git commit, working-tree
changes and untracked file. This check took 16.782 s on stock Apple
Container 1.7.1. The Mac-side source retained its original contents.
[Executable checkout example](../examples/devcontainers/verify-volume-workspace.mjs)

```sh
DOCKAIR_TEST_VOLUME_WORKSPACE=1 make test-native FILTER=nativeDevContainersVolumeWorkspace
```

### Use the remote user's login profile

With `userEnvProbe` omitted, Dev Containers CLI uses its default `loginInteractiveShell` probe.
In the `node:22-alpine` workspace, the non-root `node` user's `/home/node/.profile` added
`/home/node/.local/bin` to `PATH` and exported a value. An ordinary `devcontainer exec`
command found an executable by name in that directory, observed the exported value and ran as
UID 1000. The profile also recorded that the probed shell was interactive. A raw non-login
`docker exec` and a CLI exec with `--default-user-env-probe none` both lacked the value and
the executable on their paths.

After a private DockAir gateway restart, the real CLI picked up a fresh value in the same guest.
Its container ID, start time and Linux boot ID matched. This CLI case passed in 6.880 s on stock
Apple Container 1.7.1 with Dev Containers CLI 0.89.0 and restored the native resource inventory.
To repeat with the release binary, the pinned example dependencies and a cached `node:22-alpine`,
start Apple Container and run the command below. [Shell probe verifier](../examples/devcontainers/verify-shell-probe.mjs)

```sh
DOCKAIR_TEST_DEVCONTAINERS_PROFILE=1 make test-native FILTER=nativeDevContainersDefaultShellProbe
```

### Read group-owned files as the remote user

To give an image-based Dev Container access to a Linux group-owned file, specify
its numeric GID in `runArgs`. For example, the following fragment adds GID 4242 to
the non-root `node` user in a `node:22-alpine` workspace.

```json
{
  "containerUser": "node",
  "remoteUser": "node",
  "runArgs": ["--group-add", "4242"]
}
```

The group applies to the container entrypoint and to processes started by
`devcontainer exec` or `docker exec`, including commands that specify a user.
Repeat `--group-add` for each additional GID. DockAir accepts numeric GIDs from
0 to 2147483647. To look up a group name, run `getent group NAME` in the chosen
image if it includes `getent`.

The shell-probe verifier above checks that UID 1000 can read a root-owned file
with mode 0440 and GID 4242 and receives a permission error for another file
with mode 0440 and GID 4344. Both files live on the guest Linux filesystem.
On stock Apple Container 1.7.1, both access checks passed before and after
restarting DockAir. The same guest and container remained running throughout.

## Dockerfile and local Feature workflow

The [build configuration](../examples/devcontainers/build/.devcontainer/devcontainer.json) uses a multi-stage [Dockerfile](../examples/devcontainers/build/.devcontainer/Dockerfile), a local [v2 Feature](../examples/devcontainers/build/.devcontainer/features/proof/devcontainer-feature.json), root for workspace operations, 512 MiB memory and one vCPU. Its [native scenario](../examples/devcontainers/verify-build.mjs) checks the actual CLI-generated Docker-driver Buildx build.

| Operation | Evidence |
| --- | --- |
| Build context | `COPY` reads the selected context's proof file |
| Build target and argument | The `development` target retains the right proof; the unused final stage would overwrite it; the build argument is checked during build and guest exec |
| Local Feature | `install.sh` runs as root, receives the configured option and installs an executable tool |
| Feature environment | Image `Config.Env` and guest exec include `DOCKAIR_FEATURE_PROOF`; the CLI does not repeat it in merged `containerEnv` |
| Feature metadata | `devcontainer.metadata` includes the Feature ID and lifecycle command |
| Lifecycle | Feature and configuration `postCreateCommand` run once; `postStartCommand` repeats after restart; `postAttachCommand` runs on each `up` |
| Non-root tool execution | An existing `developer` user has UID 1000 and runs the installed tool |
| Reuse and restart | Repeated `up` and stop/up retain the same container ID and installed tool |
| Cleanup | Containers, anonymous volumes and the uniquely tagged build image are removed |

This verifies a local Feature with no external dependencies. The separate registry scenario below exercises one public Feature, and the UID scenario exercises a derived local base. The CLI appends Feature stages to the Dockerfile.

### Order two local Features

When both local Features are listed in `devcontainer.json`, a consumer can request that its producer run first. In the consumer's `devcontainer-feature.json`, set `"installsAfter": ["./features/producer"]` to match the producer's reference in `devcontainer.json`.

On stock Apple Container, the consumer initially ran first and failed because its input was missing. Adding `installsAfter` allowed the same checkout to build. `devcontainer exec` ran as UID 1000 and read the producer's fresh value from the consumer's output. The build steps and guest had networking disabled.

To repeat with Dev Containers CLI dependencies installed under `examples/devcontainers`, the cached `mcr.microsoft.com/devcontainers/base:alpine3.22` image, a configured Apple builder and a signed release binary, run

```sh
DOCKAIR_TEST_DEVCONTAINERS_FEATURE_ORDER=1 make test-native FILTER=nativeDevContainersFeatureInstallOrder
```

### Install transitive Features from an OCI registry

A workspace can list just the top-level Feature in `devcontainer.json`.
In the native check, its `dependsOn` declared an intermediate Feature,
which depended on a producer. The unmodified Dev Containers CLI fetched
all three from an authenticated loopback HTTPS registry and recorded the
manifest digests in `devcontainer-lock.json`. The stock ARM64 workspace
read the fresh value after each installer ran in dependency order.

Run with the same base image and builder as the local ordering check,
OpenSSL, and Go 1.24 or later with the test registry's Go modules cached.

```sh
DOCKAIR_TEST_DEVCONTAINERS_TRANSITIVE_FEATURES=1 make test-native FILTER=nativeDevContainersTransitiveOCIFeatures
```

[Registry and guest verification](VERIFICATION.md#transitive-dev-container-features-from-an-oci-registry)

#### Open the Feature workspace in VS Code

On November 27, 2026, VS Code 1.148.0 and its installed Dev Containers
extension 0.469.0 ran **Dev Containers: Reopen in Container** from a fresh
local workspace. The workspace declared the consumer by tag. The extension
fetched the consumer, intermediate and producer installer layers from the
authenticated HTTPS registry. Its lockfile contained the three expected
manifest digests and both dependency edges.

The editor saved and ran two shell tasks in the ARM64 workspace as
`vscode` (UID 1000). Each read the installer sequence
`producer → intermediate → consumer` and the consumer's output derived
from the producer's fresh value. The native test passed in 140.114 seconds
and restored the initial Apple inventory, including the builder's stopped
state. [Test and cleanup checks](../Tests/DockAirCoreTests/NativeWorkspaceConsistencyTests.swift)

Use the prerequisites above with a running stock Apple Container service,
Docker Buildx, VS Code installed under `/Applications`, and its Dev
Containers extension installed locally. The test starts a loopback registry,
generates a one-day TLS certificate and places its disposable credential
in a private Docker configuration. It opens VS Code with a temporary home
and profile. The first open can download the matching VS Code Server.

```sh
DOCKAIR_TEST_EDITOR_TRANSITIVE_FEATURES=1 make test-native FILTER=nativeDevContainersEditorTransitiveOCIFeatures
```

## Compose application workspace

### Cold start the official PostgreSQL template

Dev Containers CLI 0.89.0 can create the Python/PostgreSQL template from
an empty project on a dedicated pod-enabled gateway. Start in the applied
template's workspace with a working Compose/Buildx setup and the template's
Linux/ARM64 images available to the selected Apple service. Give the gateway
and Dev Containers the same project name. Install the optional pod bundle as
described in [installation](INSTALLATION.md#opt-in-to-linuxpod-from-an-installed-command).
Put the project data directory on the same APFS
volume as the stock image snapshots.

```sh
export DOCKAIR_HOME="$HOME/.dockair-pgeditor"
export DOCKAIR_SOCKET="$DOCKAIR_HOME/docker.sock"
export DOCKAIR_ENGINE_POD_PROJECT=pgeditor
export COMPOSE_PROJECT_NAME="$DOCKAIR_ENGINE_POD_PROJECT"
unset DOCKER_CONTEXT COMPOSE_FILE
export DOCKER_HOST="unix://$DOCKAIR_SOCKET"
dockair start
devcontainer up --workspace-folder .
devcontainer exec --workspace-folder . id -un
docker compose -f .devcontainer/docker-compose.yml ps
```

`devcontainer up` was the first workload command in the native run. The
template kept its upstream Compose and Dev Container files and used the
default `3.15-trixie` Dockerfile option. Workspace labels resolved the
editor to the same ID returned by the CLI. The `vscode` user read a host
edit, saved a file through the workspace bind and queried PostgreSQL on
`127.0.0.1`. To keep the database across sessions, use
`docker compose -f .devcontainer/docker-compose.yml down`. Add
`--volumes` to remove the project volumes, then run `dockair stop`.
VS Code also opened the checkout and rebuilt its running app while PostgreSQL
kept its container, VM and database process.
[Template and reproduction](VERIFICATION.md#cold-starts-through-docker-compose-and-dev-containers)

The official **Go & PostgreSQL** template uses the same dedicated-gateway
setup. Apply the template with its default image variant, `1.27-trixie`,
in a separate workspace and choose a fresh gateway directory and Compose
project name. Run `devcontainer up --workspace-folder .`, then
`devcontainer exec --workspace-folder . go version`. The native run compiled
and tested a Go client as `vscode` and read back its committed PostgreSQL row
using the template's `POSTGRES_HOSTNAME=localhost`. Keep the database health
check and the app's debugger options in the template. VS Code also
cold-opened a second checkout and saved and executed two edits as UID 1000.
[Go workspace verification](VERIFICATION.md#official-go-and-postgresql-dev-container)

#### Open the local checkout in VS Code

Start the dedicated gateway from the shell setup above. An existing VS Code
window can retain its earlier environment. Run this snippet in the gateway
shell to give the extension the same Docker socket, project and builder.
Enter the two paths it prints in this workspace's VS Code profile settings.

```sh
python3 - <<'PY'
import os, shlex, shutil
from pathlib import Path

folder = Path(os.environ["DOCKAIR_HOME"]) / "code-bin"
folder.mkdir(mode=0o700, exist_ok=True)
docker = Path(shutil.which("docker")).resolve(strict=True)
wrapper = folder / "docker"
keys = ("DOCKER_HOST", "COMPOSE_PROJECT_NAME", "DOCKER_CONFIG", "BUILDX_BUILDER")
exports = "".join(f"export {k}={shlex.quote(os.environ[k])}\n" for k in keys if k in os.environ)
wrapper.write_text('#!/bin/sh\nunset DOCKER_CONTEXT\n' + exports + f'exec {shlex.quote(str(docker))} "$@"\n')
compose = folder / "docker-compose"
compose.write_text(f'#!/bin/sh\nexec {shlex.quote(str(wrapper))} compose "$@"\n')
for setting, path in (("dockerPath", wrapper), ("dockerComposePath", compose)):
    path.chmod(0o700)
    print(f"dev.containers.{setting} = {path}")
PY
```

Open the applied template's local folder and run **Dev Containers: Reopen in
Container**. In the acceptance run, VS Code 1.148.0 and Dev Containers
0.469.0 issued this public command before any workload existed. The extension
started the unchanged template, opened the workspace as `vscode` (UID 1000),
and saved two editor changes. A separately authenticated SQL query reached
PostgreSQL over loopback. The extension's external `vscode` cache retained its
contents after `compose down -v`. The run used locally cached image inputs and
a working builder.

A fresh VM for a project selected with `DOCKAIR_ENGINE_POD_PROJECT` has a
2 GiB memory budget shared by the services in that VM. The official template
saved two edits with a diagnostic service added and removed between saves.
The earlier 1 GiB VM ran out of memory during the same workflow. A running
project retains its original allocation until its VM is recreated.
[Editor and database verification](VERIFICATION.md#changing-service-membership-while-postgresql-stays-online)

After changing the app's Dockerfile or adding a host directory to the app's
Compose `volumes`, run **Dev Containers: Rebuild Container** in the remote
window. Keep the app's existing mounts and namespace owner. In the official
template, the rebuilt app read a new read-only directory as UID 1000, saved
the document and queried a row committed before the rebuild. PostgreSQL kept
its boot ID and postmaster start time. To remove or replace an existing app
mount, run
`docker compose -f .devcontainer/docker-compose.yml down` and reopen the
checkout. This retains the database volume and restarts PostgreSQL.
[Fresh bind verification](VERIFICATION.md#adding-a-host-directory-during-vs-code-rebuild)

When the database moves between existing project networks, apply the edit
with a project-wide `docker compose -f .devcontainer/docker-compose.yml up -d`.
The database and workspace restart in a new shared namespace. Reopen the
workspace to attach to its new container. Named volumes retain their data.
[Shared namespace verification](VERIFICATION.md#moving-postgresql-with-a-shared-network-namespace)

### Attach to an explicitly started workspace

A workspace that needs `network_mode: service:db` can start both Linux/ARM64
services with `dockair compose pod up`. Use a gateway with the same data
directory. When the workspace's Dev Container configuration names the
selected Compose files and editor service, DockAir supplies the workspace
labels automatically. `devcontainer up --workspace-folder .` reuses the
running member and runs its configured `postStartCommand`. A later
`devcontainer exec --workspace-folder .` uses the configured workspace
folder and `remoteEnv`. The unchanged upstream PostgreSQL template passed
both commands after its pod started.
[Compose pod example](../examples/compose-pod/README.md)

In VS Code select **Dev Containers: Attach to Running Container…**, choose
`PROJECT-app-1`, and open the mounted workspace folder. VS Code's Docker CLI
must point at a DockAir gateway using the pod's data directory. The editor
saved a document over that socket in the native attachment check.
[VS Code attachment verification](VERIFICATION.md#attach-vs-code-to-a-running-compose-pod)

The Compose configuration selects the Python `app` service and `/app` workspace, with root, no UID update or environment probe, and the normal application command. Its native verifier copies the project into a fresh checkout and uses a private DockAir gateway, Docker configuration and CLI user-data directory. [Compose configuration](../examples/compose-development/.devcontainer/devcontainer.json) · [Python/PostgreSQL application](../examples/compose-development/README.md) · [Verifier](../examples/devcontainers/verify-compose.mjs)

| Operation | Evidence |
| --- | --- |
| Build and startup | CLI-generated Compose build and run overrides start the application and PostgreSQL |
| Application and database | Guest HTTP returns the expected message. A request through the published host loopback port increments the database, and SQL through Compose exec reads the committed value. |
| Workspace and environment | Exec uses `/app`, receives `remoteEnv` and writes a file visible on the host |
| Lifecycle | `postCreateCommand` runs once; `postStartCommand` runs again after stop/up |
| Reuse and restart | Repeated `up` and stop/up retain the app's container ID |
| Cleanup | The unique project, database volume and generated app image are removed |

On stock Apple Container 1.7.1, Dev Containers CLI 0.89.0 with Compose 5.8.0
and Buildx 0.39.1 built and started the workspace using the ordinary macOS
temporary directory and default Bake filesystem entitlements. The CLI wrote
`Dockerfile-with-features` in the host temp directory outside the checkout.
The verifier reads the generated Compose override to check the resolved path
and removes that invocation's file at teardown. On 2026-11-22 the native
case passed in **22.21 seconds** with the checked-in editor configuration.
The earlier fresh-checkout run passed in **23.04 seconds**.

The earlier Compose 5.6.0 run rejected the same out-of-context Dockerfile
before contacting DockAir. That version passed when the fixture placed its
generated Dockerfile inside the build context. [Historical test record](VERIFICATION.md) · [Bake filesystem entitlements](https://docs.docker.com/reference/cli/docker/buildx/bake/#allow-extra-privileged-entitlement---allow)

```sh
make test-native FILTER=nativeDevContainersCompose \
  DOCKAIR_TEST_BUILD=1 DOCKAIR_TEST_DEVCONTAINERS=1
```

### Rebuild a Dockerfile workspace from VS Code

With a Dockerfile-backed workspace open in a Dev Container, save your edits,
change the Dockerfile and choose **Dev Containers: Rebuild Container** from the
command palette. The replacement image supplies files baked into the guest.
Files saved in the bind-mounted workspace stay in the Mac checkout.

To run the editor check, start Apple Container and its configured builder,
build the release CLI, and cache `mcr.microsoft.com/devcontainers/base:alpine3.22`.
The verifier opens a private VS Code profile using the installed Dev Containers
extension. It saves a file through the remote editor, edits the disposable
Dockerfile and invokes the extension's rebuild command. A fresh editor
connection reads the new baked file, checks the first edit and saves a second
line. The command prints the path to the session manifest and Code logs.

```sh
node examples/devcontainers/verify-ide-rebuild.mjs
```

### Compose workspace in VS Code

Open `examples/compose-development` in VS Code and choose **Dev Containers:
Reopen in Container**. The checked-in configuration starts the Python app and
PostgreSQL and opens the app workspace at `/app`. [Checkout and terminal example](../examples/compose-development/README.md#open-in-vs-code)

After changing the app's Dockerfile, choose **Dev Containers: Rebuild Container**.
In the stock editor check, the replacement app reopened the saved workspace
file and read its committed PostgreSQL row. The database kept its container,
boot and named volume. Reproduce the check with the signed release CLI,
a configured Apple builder, and the example's Python and PostgreSQL images.

```sh
DOCKAIR_TEST_IDE_COMPOSE_REBUILD=1 make test-native FILTER=nativeDevContainersComposeEditorRebuild
```

[Compose editor rebuild results](VERIFICATION.md#vs-code-rebuild-of-a-compose-workspace)

On November 22, the installed Dev Containers extension 0.469.0 in VS Code
1.147.0 built the Python/PostgreSQL checkout from an empty private DockAir
gateway on stock Apple Container 1.7.1. It opened `/app` in a new remote
window. The disposable extension displayed a document in the editor, edited
it and saved it. It verified that the modified document became clean while
remaining open. Independent reads found the challenge bytes in both the
host checkout and the app container.

The private gateway then stopped for eight seconds. A plain Docker inspection
failed while its socket was absent and the reconnecting client recovered in
8.304 seconds. The same Code session saved a new challenge after restart.
The app and PostgreSQL retained their container IDs and native start times.
The checked-in overlay gave the app 2,147,483,648 bytes. The two editor saves
took 207 ms and 1.777 s. This checks the supported editor
API in a real Code window. Manual observations of the save and connection
indicators use the separate five-stage procedure below.

Use a running Apple Container service, a current `bin/dockair` from
`make build`, Node.js, and `docker`, `docker-compose` and `docker-buildx` on
`PATH`. This verifier uses VS Code in `/Applications` and the Dev Containers
extension installed under `~/.vscode/extensions`. A cold run downloads the
matching Alpine arm64 Code server and the app's dependencies. The fixture
assigns 2 GiB to the app and 512 MiB to PostgreSQL.

```sh
node examples/devcontainers/verify-ide.mjs prepare --compose
node examples/devcontainers/verify-ide-api.mjs run /private/tmp/dockair-ide-SESSION/session.json
```

Use the manifest path printed by the first command. The runner opens and
closes its own window and removes the private project and gateway. The
recorded run retained the manifest and reconnect timings in
`/private/tmp/dockair-ide-gqz3Vq/session.json`, editor operations in
`/private/tmp/dockair-ide-gqz3Vq/api-probe.jsonl`, and Code logs under
`/private/tmp/dockair-ide-gqz3Vq/code-data/logs/20261122T052412/`.
The independent SDK check found the same 40 image references and digests,
stopped builder, one network and zero volumes after cleanup.
[IDE fixture](../examples/devcontainers/verify-ide.mjs) · [Editor and host verification](../examples/devcontainers/verify-ide-api.mjs) · [Disposable extension](../examples/devcontainers/api-probe/extension.js)

### Stage and unstage a saved file in Source Control

The disposable Compose workspace includes a one-file Git repository, a local
baseline commit, and a non-root editor user. The real Code window saves a fresh
edit and invokes the bundled Git extension's **Stage All Changes** command. A
separate Linux Git process reads the index, commit, and working tree. After
the private gateway restarts, the same window invokes **Unstage All Changes**.
The verifier checks that the index again contains the baseline and that the
Mac and guest still read the saved edit. Each run uses a private Code profile
with Git configuration copying and credential forwarding disabled.

```sh
node examples/devcontainers/verify-ide.mjs prepare --compose --scm
node examples/devcontainers/verify-ide-api.mjs run /private/tmp/dockair-ide-SESSION/session.json
```

Use the manifest printed by `prepare`. The fixture adds Git to its disposable
Alpine app image and stores both index checks in `composeEditor.sourceControl`
in the manifest. A cold build needs access to the Alpine package repository.

On November 22, VS Code 1.147.0 and Dev Containers 0.469.0 ran this check on
stock Apple Container 1.7.1 as the Linux `developer` user, UID 503. Git staged
the edit in 347 ms. The staged contents survived an 8.244 s gateway reconnect.
Git then unstaged the edit in 225 ms. The original Git commit stayed in place,
and the edited bytes remained on the Mac and in the guest. Both containers
kept their IDs and start times. After cleanup the Apple SDK found the original
stopped builder, one network, zero volumes and all 40 image references and
digests. The command and index receipt is at
`.build/temp/developer-opossum-hQ4ZlW1i/scm-postflight/editor-source-control-receipt.json`.

### Format JavaScript with a remote workspace extension

To use Prettier in the Compose workspace, add this property to
`.devcontainer/devcontainer.json` and reopen the folder in its container.
The Dev Containers extension installs Prettier in the app container. A cold
install requires access to the VS Code extension gallery.

```json
{
  "customizations": {
    "vscode": { "extensions": ["esbenp.prettier-vscode@12.4.0"] }
  }
}
```

To test the same setting in a disposable checkout, use the Compose editor
prerequisites above and the manifest printed by the first command.

```sh
node examples/devcontainers/verify-ide.mjs prepare --compose --formatter
node examples/devcontainers/verify-ide-api.mjs run /private/tmp/dockair-ide-SESSION/session.json
```

The probe invokes Prettier's own command on a fresh JavaScript file before
and after a private gateway restart. The verifier checks the project's
single-quote and semicolon preferences in both the Mac checkout and Linux
workspace. It also reads the installed extension manifest and activation
record from the app container's VS Code server.

On November 22, 2026, VS Code 1.147.0 and Dev Containers 0.469.0 installed
Prettier 12.4.0 on stock Apple Container 1.7.1. The guest's
`exthost1/remoteexthost.log` recorded activation. Formatting and saving took
3.40 seconds for the first file and 3.56 seconds for the second. Between
them a Docker inspection recovered after an 8.145-second private gateway
restart. App and database IDs and start times matched across the restart.
The session manifest with the two guest filenames and installed package path
is `/private/tmp/dockair-ide-bkJomw/session.json`.

### Non-root editor tasks

Pass `--non-root` to run the same Compose checkout as an editor user named
`developer`. The fixture adds this account to the disposable app image with
the current macOS user's UID so it can write to the private bind-mounted
checkout. It selects `remoteUser: developer` and leaves
`updateRemoteUserUID` disabled. The application keeps its normal Compose
command. The prerequisites are the same as for the Compose editor check above.

```sh
node examples/devcontainers/verify-ide.mjs prepare --compose --non-root
node examples/devcontainers/verify-ide-api.mjs run /private/tmp/dockair-ide-SESSION/session.json
```

On November 22, VS Code opened a Python file in the remote editor, edited
and saved it, then ran the saved file as a workspace task. The process
reported Linux, user `developer`, effective UID 503 and working directory
`/app`. A second edit, save and task ran in the same editor session after
the private gateway reconnected in 8.267 seconds. Both tasks exited zero.
Independent host and guest reads matched the challenge and SHA-256 of each
saved version. The app and PostgreSQL retained their IDs and start times.
The saves took 265 ms and 1.777 s. The tasks took 1.132 s and 3.480 s.

The run retained both task receipts in
`/private/tmp/dockair-ide-p8bjkV/session.json` and editor timings in
`/private/tmp/dockair-ide-p8bjkV/api-probe.jsonl`. The Code profile and
extension were isolated from the user's windows and settings. After cleanup,
the Apple SDK found the original 40 image references and digests, one
stopped builder, one network and zero volumes.

### Attach the Node.js debugger

The Compose editor fixture can run a Node.js order worker alongside the
Python app. Its VS Code launch configuration attaches the bundled JavaScript
debugger to port 9229 on the app container's loopback interface. The
project publishes only its ordinary application port. [Workspace launch configuration](../examples/devcontainers/node-debug/launch.json)

```sh
node examples/devcontainers/verify-ide.mjs prepare --compose --non-root --debug
node examples/devcontainers/verify-ide-api.mjs run /private/tmp/dockair-ide-SESSION/session.json
```

On November 22, VS Code 1.147.0, Dev Containers 0.469.0 and the bundled
JavaScript Debugger 1.140.1 attached to Node 24.22.3 on stock Apple
Container 1.7.1. Both jobs stopped on the requested source line in
`/app/orders.cjs` as Linux user `developer` (UID 503). The debugger read
82 units in the first paused frame and 111 in a fresh job after an 8.173 s
gateway reconnection. Continuing the jobs produced totals of 574 and 777.
The host and guest independently read both completion files and matched
their process IDs to the paused frames. The attach, evaluate and resume
rounds took 3.141 s and 1.491 s. The app and PostgreSQL retained their
original IDs and start times. A fresh SDK inventory matched the original
stopped builder, one network, zero volumes and 40 image references and
digests after cleanup.

For an interactive run in a prepared workspace, start `node orders.cjs sample 4`
in the remote terminal, set a breakpoint on `const total = units * 7`,
and choose **Attach to the order worker** in Run and Debug. Inspect
`orderId` and `units` in the paused frame. Run
`touch .dockair-order-sample.release` from a second remote terminal,
remove the breakpoint and continue. The worker writes its result to
`.dockair-order-sample.done.json`. [Example workload](../examples/devcontainers/node-debug/orders.cjs)

## Registry templates and Features

### Compile TypeScript in the official standalone template

The official Node.js & TypeScript template can open as a standalone Dev
Container. Dev Containers CLI 0.89.0 applied the published
`typescript-node:5.0.0` OCI template by manifest digest
`sha256:9d384030f856ebeab5d80d2db070dea0e7a0b51e68c5d1b2504df277ee425c4b`.
Its unchanged default configuration selected
`mcr.microsoft.com/devcontainers/typescript-node:4-24-trixie`. On stock
Apple Container 1.7.1, the ARM64 image ran as `node` (UID 1000), compiled a
dependency-free TypeScript program with TypeScript 6.0.3, and passed a Node
24.16.0 built-in test. The cached ARM64 manifest was
`sha256:524a44f784d4db1861ea005fbf4978c82400a137fb768a8638b3ff5a38418b82`.

VS Code 1.148.0 and Dev Containers 0.469.0 cold-opened a second workspace,
saved two different TypeScript programs, and ran a task that compiled and
executed each as `node`. The editor configuration added only
`"runArgs": ["--memory=2g"]` to the rendered template; Docker inspect
confirmed the 2 GiB limit, and the check allowed 120 seconds per task. Two
earlier editor attempts with the unmodified
1 GiB default saved their first file but did not finish the compiler task
within 30 seconds. In a separately interrupted diagnostic run, the compiler
had entered the task and the guest had about 59 MiB available, with no cgroup
OOM events. That diagnostic did not establish a 120-second failure.

With a signed `bin/dockair`, the pinned example CLI dependencies, a running
Apple service and the ARM64 image already staged, run the CLI and editor
checks separately. Template application requires access to the public OCI
registry. The editor check also needs the installed VS Code Dev Containers
extension. Both use private gateway state and remove their owned resources.

```sh
python3 -B runtime/pod/verify_typescript_template.py --dockair bin/dockair
python3 -B runtime/pod/verify_typescript_template.py --dockair bin/dockair --editor
```

The [registry scenario](../examples/devcontainers/verify-registry.mjs) downloads and renders the official `ghcr.io/devcontainers/templates/alpine:3.5.0` template with `imageVariant: "3.22"`, then adds `ghcr.io/devcontainers/features/common-utils:2` through `templates apply`. It retains the template's `mcr.microsoft.com/devcontainers/base:alpine3.22` image and adds bounded test settings: root, no UID update or environment probe, one CPU and 1 GiB memory. It checks registry Feature metadata, Bash/Git execution, workspace content and lifecycle behavior. The generated lock records the resolved OCI digest and integrity; frozen-lock reuse and restart must retain both the container ID and exact lock bytes.

A second case applies `ghcr.io/devcontainers/templates/docker-existing-dockerfile:1.3.2` and uses its generated `.devcontainer/Dockerfile` / `..` context unchanged. A supplied Alpine Dockerfile creates a proof file, and the same registry Feature installs Git. The script verifies the proof, tool and frozen-lock reuse. These two templates cover image and Dockerfile configurations; they do not certify every template or Feature installer. Feature options disable Zsh/Oh My Zsh, package upgrades and user creation.

The original registry run used a populated builder cache after cold download failures. Version 0.19 fixes premature HTTP/2 stream closure and permits bounded gRPC bandwidth-probe traffic. A fresh Docker-driver build from `mcr.microsoft.com/devcontainers/base:ubuntu-24.04` downloaded its 155.71 MB, 74.30 MB, 28.86 MB and 13.46 MB layers, then returned a proof through local output. The original Alpine registry fixture and additional cold images remain separate checks. The harness does not reset shared cache or automatically warm the builder to hide a failure.

### Run a sibling container from a Dev Container

The official Docker-outside-of-Docker Feature installs a Linux Docker CLI and connects it to DockAir on the Mac. Use this with a trusted workspace. Any process that can open the forwarded socket can call the gateway API, including starting containers with host bind mounts and accessing the shared image store. The verified configuration runs the Dev Container as root with `--network=none`. The socket still works with guest networking disabled. [Upstream Feature](https://github.com/devcontainers/features/tree/main/src/docker-outside-of-docker)

Select the DockAir Docker context on the Mac. Put the following in `.devcontainer/devcontainer.json`, replacing the example `source` with the **absolute Mac path** of that gateway's socket. The default is `$HOME/.dockair/docker.sock`. The Feature makes the socket available inside the Dev Container at `/var/run/docker.sock`.

```json
{
  "image": "swift:6.3-noble",
  "containerUser": "root",
  "remoteUser": "root",
  "updateRemoteUserUID": false,
  "userEnvProbe": "none",
  "features": {
    "ghcr.io/devcontainers/features/docker-outside-of-docker:1.10.3": {
      "moby": false,
      "installDockerBuildx": false,
      "dockerDashComposeVersion": "none",
      "installDockerComposeSwitch": false
    }
  },
  "mounts": [
    { "type": "bind", "source": "/absolute/path/to/dockair/docker.sock", "target": "/var/run/docker-host.sock" }
  ],
  "remoteEnv": { "LOCAL_WORKSPACE_FOLDER": "${localWorkspaceFolder}" },
  "runArgs": ["--network=none", "--pull=never", "--cpus=1", "--memory=512m"]
}
```

The gateway resolves a sibling's bind source on the Mac. `LOCAL_WORKSPACE_FOLDER` supplies the Mac path to the checkout. For example, when the workspace is the DockAir checkout, the Linux Docker CLI can mount its `docs` directory in a sibling and read the first line of this guide.

```sh
id=$(docker create --pull never --network none \
  --mount "type=bind,source=$LOCAL_WORKSPACE_FOLDER/docs,target=/task" \
  alpine:3.22 head -n 1 /task/DEVCONTAINERS.md)
docker start -a "$id"
docker inspect --format '{{.State.ExitCode}}' "$id"
docker rm "$id"
```

On stock Apple Container 1.7.1, Dev Containers CLI 0.89.0 and the Feature's Linux Docker CLI 29.10.0 passed this native check in 41.096 seconds. The Mac and the Dev Container inspected the same sibling ID and read the file it wrote. The test removed the sibling, the Dev Container and the fixture's image tag, and restored the original resource inventory. [Native verifier](../examples/devcontainers/verify-outside-docker.mjs)

To repeat, use a running stock Apple Container service, a configured Apple builder, cached `swift:6.3-noble` and `alpine:3.22` images, Docker with Buildx, and the dependencies from `npm ci --prefix examples/devcontainers`. Building the Feature needs public registry and package access. Run from the DockAir checkout with its signed release binary at `bin/dockair`.

```sh
DOCKAIR_TEST_DEVCONTAINERS_OUTSIDE_DOCKER=1 make test-native FILTER=nativeDevContainersOutsideDocker
```

## UID rewrites and local base images

The [UID scenario](../examples/devcontainers/verify-uid.mjs) builds the pinned CLI's actual `scripts/updateUID.Dockerfile` using the public Alpine Dev Container base, checks rewritten `vscode` IDs and home ownership, and derives another UID image from a previously loaded local-only build. If the requested host GID belongs to another existing group, the CLI script preserves the old GID; on this machine host `503:20` becomes guest `503:1000`, because Alpine's `dialout` group already owns GID 20. Expectations are derived from each base's group table.

CLI 0.89.0 disables automatic UID updates on macOS. A temporary Node preloader changes only the test process's platform to Linux and exercises the CLI's UID branch with actual host IDs. Its generated local-base UID build now succeeds. The scenario verifies the derived image, `developer` UID/GID and home ownership, non-root Feature execution, and a workspace write reaching the host. A separate modern Buildx invocation repeats the local-base UID derivation. This verifies the forced CLI branch on this macOS gateway; it does not certify a native Linux host. The preloader leaves the installed CLI unchanged.

Docker-driver Buildx resolves tagged native images through a read-only OCI session store. Source policies match escaped, anchored image references and leave Dockerfile stage names intact. Explicit `--pull` bypasses native-image policy injection. The separate raw remote BuildKit proxy does not provide this adapter.

## VS Code staged editor verification

The manual [IDE helper](../examples/devcontainers/verify-ide.mjs) prepares a private gateway, an isolated VS Code profile and a Docker wrapper bound to that gateway. It uses the installed Dev Containers extension and copies the build configuration with **2 GiB RAM and one CPU** for the IDE. The copy sets `shutdownAction: "none"` so closing the test client cannot stop the guest and invalidate recovery verification. **Reopen in Container** reuses the CLI-created container and installs the matching Alpine arm64 VS Code server. The integrated guest terminal executes the Feature tool and architecture check; subsequent remote-editor saves pass independent exact-content checks on both host and guest.

New fixtures use the [Docker reconnect helper](../scripts/docker-reconnect.mjs). For the selected local Unix socket, it retries `inspect` only on missing/refused socket connection errors for up to 30 seconds. It waits for that socket before starting `exec`, then launches the command exactly once. API errors, permission failures, explicit host/context overrides and other commands pass through without retries. Inspection output is buffered up to 16 MiB so failed-attempt `[]` output cannot contaminate the successful JSON. Cancellation stops waiting and forwards its signal. A socket can still disappear between the exec preflight and its single launch; the helper does not replay that command. The generated wrapper pins the actual Node/Docker paths and endpoint, and the session retains its selected init image across gateway restarts. Existing fixtures keep their original wrapper until recreated.

To use the helper with your ordinary DockAir endpoint, generate an executable wrapper:

```sh
node scripts/make-docker-wrapper.mjs
# For a different gateway:
node scripts/make-docker-wrapper.mjs --socket /absolute/private/docker.sock --output ./bin/docker-ide-private
```

The [generator](../scripts/make-docker-wrapper.mjs) prints the absolute `dev.containers.dockerPath` setting to add to your Code settings. Its default is `DOCKAIR_SOCKET`, then `DOCKAIR_HOME/docker.sock`, then `~/.dockair/docker.sock`. It pins Node/Docker paths and the chosen endpoint while preserving the ordinary Docker configuration. It only creates the wrapper; it does not change Code settings, start a gateway or select a global Docker context. The stock guest is supported; the historical patched guest is not required. Reload the remote window after setting the path.

The first corrected 2 GiB run passed all five file checkpoints and final verification, retaining its original container ID and native start time. A later replay showed why file delivery alone is insufficient: its settled challenge initially missed the host file, then reached disk while Code continued displaying a dirty marker and pending save. The 512 MiB replay also left its post-reconnect edit pending despite host-file delivery. Protocol 3 therefore adds explicit manual editor-ready observations; neither failing replay passed the stricter baseline or entered the optional soak. An independent raw exec replay proved output loss at the old 64-frame queue limit, and the fix waits for socket delivery instead of dropping burst output. It does not resolve every IDE symptom. The [run ledger](VERIFICATION.md) retains the failures and the earlier passing file-delivery replay.

A later default 2 GiB session passed protocol 3's baseline, then stalled on its sixth soak save. A separate isolated launch with `--disable-background-timer-throttling` passed all five baseline stages and six fresh editor-ready saves over **643.354 seconds**, including two additional gateway restarts without a VM restart. Window placement changed to recover desktop-tool input, and occlusion during that successful soak is unconfirmed. A same-profile ordinary launch without the flag also passes all five stages and six fresh editor-ready saves over **641.700 seconds**, with two additional gateway restarts. Those bounded passes do not eliminate the earlier intermittent failures.

A later automated API probe reproduced **36–37 second save/write delays with the ordinary window covered**, after earlier operations passed. The first timer-flag comparison passed 28 saves over 332 seconds; the covered replay passed **29 saves over 476.550 seconds**, with no five-second warnings. See the [verification ledger](VERIFICATION.md). To prepare an isolated timer comparison, use `DOCKAIR_IDE_TIMER_CONTROL=1 node examples/devcontainers/verify-ide.mjs prepare` and launch its printed arguments. This records the flag in the session; it changes no global Code setting and does not fix the separate native duplex-stream failure below. The flag must reach a newly started Code process; passing it to an already running ordinary instance is not sufficient evidence. Automated API checks do not replace manual editor-ready observations.

Use the generated Docker reconnect wrapper if you restart DockAir while editing.
On stock Apple Container, VS Code 1.148.0 and Dev Containers 0.469.0
automatically reconnected when the extension inspected its workspace during
an eight-second gateway outage. The same remote window saved and ran a fresh
Python edit as UID 503. Both the app and PostgreSQL kept their container IDs
and original start times. An earlier run without that protection reported
`Container no longer exists` even though the guest survived. If the gateway
stays unavailable past the wrapper's retry window, check the container with
`docker inspect` once the gateway returns and reopen the remote connection.
[Native editor reconnect check](VERIFICATION.md#vs-code-inspection-during-a-gateway-restart)

### Large duplex exec regression

The native-backed [stream check](../examples/devcontainers/verify-exec-stream.mjs) creates a uniquely labelled guest and runs five exact 5 MiB stdin/stdout round trips. It bounds each transfer and removes its own guest after success or failure:

```sh
node examples/devcontainers/verify-exec-stream.mjs
node examples/devcontainers/verify-exec-stream.mjs --native
node examples/devcontainers/verify-exec-stream.mjs --stress
node examples/devcontainers/verify-exec-stream.mjs --native --stress
```

Select DockAir with `DOCKER_HOST`, or set `DOCKAIR_VERIFY_DOCKER` to an isolated fixture's Docker wrapper. `DOCKAIR_VERIFY_IMAGE` selects a different image; the default is `alpine:3.22`. The native comparison uses Apple Container directly for exec while retaining the same owned-guest setup and cleanup. `--stress` adds twelve concurrent 50 MiB transfers, paused readers with an unrelated-exec deadline, delayed stdin consumption, stderr, EOF, nonzero exit, terminal output and cancellation under backpressure. Transfers verify exact hashes/counts and have 20-second deadlines.

History: the stock Containerization 0.42.0 guest (Apple Container 1.3.x) deadlocked on large duplex exec transfers. The failure was a circular pipe wait in the guest's shared `vminitd` I/O thread. DockAir 0.19.0 carried a scoped 0.42.0 patch (bounded nonblocking output with writable-event resumption) that passed the transfer/lifecycle controls, a 15-minute API soak with 37 saves and the 28-case concurrent matrix.

The deadlock is fixed upstream by [containerization#933](https://github.com/apple/containerization/pull/933), included in Containerization 0.47.0 and later. Apple Container 1.6.0 and 1.7.1 ship stock guests with the fix (apple/containerization 0.52.1 and 0.54.0). Verified on the stock 1.6.0 guest on 2026-10-22 and on the stock 1.7.1 guest on 2026-11-08, with no patch and no `DOCKAIR_INIT_IMAGE`; both runs gave the same results:

| Check | Result |
| --- | --- |
| `verify-exec-stream.mjs` (default) through DockAir | 5/5 exact 5 MiB round trips |
| `verify-exec-stream.mjs --stress` through DockAir | 24 rounds, all exact, no stalls or timeouts |
| `verify-exec-stream.mjs --native --stress` directly through Apple | 24 rounds, all exact, no stalls or timeouts |

The 0.42.0 patch tooling (`scripts/build-guest-init.mjs`, `scripts/guest-init/`, `scripts/patches/containerization-0.42.0-io-backpressure.patch`) was removed. The fully enabled native matrix (build, Dev Containers, Testcontainers and Compose groups) passed concurrently on the stock guests: 31 tests in 110.6 s on 1.6.0 (2026-10-22), and 30 tests with 9 newer opt-in tests skipped in 122.9 s on 1.7.1 (2026-11-08); see [VERIFICATION.md](VERIFICATION.md). The 15-minute IDE API soak passed on the stock 1.7.1 guest on 2026-11-16 (see [Automated API recovery check](#automated-api-recovery-check)). Not re-certified on 1.6.0 or 1.7.1: the timer-flag investigation, which remains 0.19 / 1.3.1 evidence. Keep the timer flag for the separate covered-window delay; all-day reliability and the earlier gateway-inspect reconnect race are not certified.

`DOCKAIR_INIT_IMAGE` still selects any init image for **new guests**; it is not required with the stock guest. The setting applies at gateway startup: stop and restart the gateway with it, and recreate existing guests to use a different image. Without it, DockAir uses the pinned default `ghcr.io/apple/containerization/vminit:0.60.1` (Apple's configured image if the runtime provides one). Restarting the native container services recovered the separate host `VMNET_FAILURE`/NO-CARRIER condition; the [verification ledger](VERIFICATION.md) retains the failed controls and recovery evidence. During a measured save/build test, avoid sleep, reloading the test window, or restarting the gateway/native services; ordinary resource contention can still slow work.

To repeat the manual check after building `bin/dockair` and installing the pinned CLI:

```sh
node examples/devcontainers/verify-ide.mjs prepare
```

The helper prints a session manifest and VS Code launch arguments. Launch VS Code with those arguments, run **Dev Containers: Reopen in Container**, then **Terminal: Create New Terminal (In Active Workspace)**. In that guest terminal:

```sh
printf '%s|%s|ide-terminal-ok\n' "$(dockair-proof)" "$(uname -m)" > ide-proof.txt
```

The helper prints a unique `ide-initial-ok:...` line. Open `ide-proof.txt` in the **remote editor**, append that line and save. Wait for the dirty marker and pending-save status to clear, with no connection error, before confirming readiness:

```sh
node examples/devcontainers/verify-ide.mjs checkpoint /private/tmp/dockair-ide-SESSION/session.json --editor-ready
```

For a controlled memory comparison, prefix `prepare` with `DOCKAIR_IDE_MEMORY=512m` (accepted values: `512m`, `1g`, `2g`, `4g`). The default is `2g`. Only the copied IDE configuration changes; the CLI build example stays at 512 MiB. The session records its resource arguments. The launch arguments enable the renderer accessibility tree for manual UI verification.

Each successful checkpoint prints the next unique editor line and required action. Keep the terminal line and all earlier editor lines, with exactly one trailing newline. For every `checkpoint`, inspect Code's save/connection state before supplying `--editor-ready`; a file reaching disk while the editor remains stuck cannot pass. Complete these five stages in order:

| Stage | Manual action before `checkpoint` |
| --- | --- |
| `initial` | Save the first editor line after integrated terminal execution |
| `repeat` | Wait at least 60 seconds after the initial checkpoint, then append and save the next line |
| `reload` | Run **Developer: Reload Window**, reopen the remote file and append/save the next line; a full isolated-client quit/relaunch is an alternative recovery control, recorded as `reloadMethod` in the session |
| `reconnect` | Restart the private gateway with the command below, reconnect VS Code to the same guest and append/save its line |
| `settled` | Wait at least 60 seconds after the reconnect checkpoint, then append/save the final fresh challenge |

Before the reconnect stage:

```sh
node examples/devcontainers/verify-ide.mjs restart-gateway /private/tmp/dockair-ide-SESSION/session.json
```

The helper stops and starts only the session's private DockAir gateway. If VS Code displays a disconnected state, use **Developer: Reload Window** to reestablish the connection. It must retain the same container ID and native start time. After recording all five checkpoints, run:

```sh
node examples/devcontainers/verify-ide.mjs check /private/tmp/dockair-ide-SESSION/session.json --editor-ready
```

Close that isolated VS Code window before cleanup:

```sh
node examples/devcontainers/verify-ide.mjs cleanup /private/tmp/dockair-ide-SESSION/session.json
```

`checkpoint` requires the operator's `--editor-ready` confirmation, compares exact host and guest file contents, verifies the workspace ownership label, the unchanged running guest and a `.vscode-server` process, then saves an ordered timestamped record including `editorReady: true`. The helper does not inspect the GUI itself. Failed proof checks clear any prior completion flag and record the failing stage; each verification Docker call has a 30-second deadline. `check` requires all five readiness records and the recorded gateway restart before repeating those checks. Earlier protocol-2 sessions contain file evidence but lack these readiness records; prepare a fresh run for protocol 3. The helper never writes `ide-proof.txt`; perform the saves in the remote editor. These are manual observations with independent content checks, not an unattended GUI test or proof of arbitrary-session reliability. `cleanup` selects containers by the exact temporary workspace label, removes named volumes from that fixture's private store and its generated image tags, and stops only its private gateway. The profile, logs and proof files remain in the printed temporary directory. The helper's disposable profile trusts the fixture authored by this repository; use it only for this check.

### Longer reconnect and save check

After the five stages and `check` pass, start an optional soak with `soak-next SESSION`. It issues one new random challenge at a time. Append it in the remote editor, retaining all earlier lines, and run `soak-save SESSION --editor-ready` after at least 60 seconds from the preceding soak checkpoint (or soak start), confirming that the editor finished saving. Repeat `soak-next` and `soak-save` for at least six fresh saves. Between completed saves, run `soak-restart SESSION`, reconnect using Code's reload prompt, then request the next challenge. Restart at least twice in different rounds.

`soak-check SESSION --editor-ready` requires the last fresh save to be at least ten minutes after soak start and at least 60 seconds after the final gateway restart; its challenge must have been issued after that restart. It repeats the exact-content and unchanged-guest checks and records `soak.verifiedAt`. A pending challenge, too few saves, insufficient elapsed time or missing recovery cannot pass. The same commands support the 512 MiB configuration. This is a bounded manual soak, not a claim of indefinite IDE reliability.

If Code retains a dirty marker, pending save or connection error, run `editor-failed SESSION` instead of confirming readiness. It records the operator's observation at the next stage and clears completion flags, including any soak result. Preserve the logs and proof, close the isolated client, then run normal cleanup. A disk-content success cannot override an unresolved client failure.

### Automated API recovery check

The disposable [API probe](../examples/devcontainers/api-probe/extension.js) measures `workspace.fs` write/read and `WorkspaceEdit` / `TextDocument.save` independently. Every successful document round requires a clean document and exact read-back; fresh filenames and reopening avoid Code's cached-model lifetime. The probe operates only in the selected remote test workspace and never writes the manual `ide-proof.txt`. Its local JSONL log records operation durations, failures and the client run ID.

The [evidence validator](../examples/devcontainers/ide-api-evidence.mjs) requires paired, unique operation starts/ends, finite nonnegative durations of at most 30 seconds, and complete, ordered successful rounds with matching clean/open save states. It rejects stalled round scheduling or completion more than 90 seconds after the last successful round; elapsed wall time alone cannot certify a soak. Outages must be distinct, ordered eight-second gaps in the selected run, with both an API operation spanning recovery and the challenged round successfully saved/read back afterward. Older runs cannot supply missing evidence. The final verifier still checks the running native identity and exact host/guest file contents; synthetic log tests do not replace those checks.

Prepare a separate fixture with the timer workaround (the 15-minute soak was first recorded with the 0.42.0 patched guest, and passed again on the stock 1.7.1 guest on 2026-11-16 with no init image override: 37 clean saves and two gateway outages in 15 min 17 s at 512 MiB; `DOCKAIR_INIT_IMAGE` may additionally be set to select another init image):

```sh
DOCKAIR_IDE_MEMORY=512m DOCKAIR_IDE_TIMER_CONTROL=1 DOCKAIR_IDE_API_PROBE=1 \
  node examples/devcontainers/verify-ide.mjs prepare
node examples/devcontainers/verify-ide-api.mjs run /private/tmp/dockair-ide-SESSION/session.json
```

`run` launches only that isolated client, waits for remote activation, and schedules two eight-second gateway outages across fresh document rounds after the probe reaches its one-minute cadence. The [outage control](../examples/devcontainers/verify-reconnect.mjs) first proves that ordinary inspection fails while the socket is absent, then checks recovered JSON, a single exec write, prompt genuine-missing-container errors and the unchanged native start time. The fifteen-minute check requires both outages within the same API run, different fresh rounds, a document API call actually waiting across each outage, successful open/clean saves, identical final host/guest contents and no operation exceeding 30 seconds. Stale schedules fail before stopping the gateway. It records `apiProbeResults`, separately from manual editor-ready flags. The runner closes its client and removes that fixture's test resources on completion or failure, retaining its profile, manifest and logs. Use a fresh fixture dedicated to this check; restarting the local client against an old 512 MiB guest can retain multiple Code server generations and has reproduced long delays.

For an already active API fixture, individual controls are available:

```sh
node examples/devcontainers/verify-reconnect.mjs /private/tmp/dockair-ide-SESSION/session.json --during-save
node examples/devcontainers/verify-ide-api.mjs /private/tmp/dockair-ide-SESSION/session.json --reconnect
make test-scripts  # all offline reconnect, generated-wrapper and evidence tests
```

The first command requires an active probe past its initial two-minute phase. The final check waits for neither an unfinished probe nor operator input: run it after the probe's `completed` event. These are supported-API and native-identity checks; they do not create manual GUI observations or establish all-day stability or arbitrary non-root/Compose IDE recovery. See the separate [Node.js debugger attachment](#attach-the-nodejs-debugger) for the bounded Compose case.

The reconnect client bounds local inspection attempts as well as retry delays by one 30-second budget. A hung inspection is terminated without emitting incomplete JSON; cancellation forwards the caller's signal and escalates to killing a signal-resistant Docker client after 250 ms. The diagnostic `DOCKAIR_DOCKER_TIMEOUT_MS` override accepts an integer from 1 through 30000 to shorten inspection/socket-preflight waits; other values retain the default. It never imposes a runtime limit on an already launched exec or replays that command. Explicit host/context overrides (including attached `-H…`/`-c…` forms), remote endpoints, genuine API errors and mutations remain non-retried. JavaScript offline tests cover these boundaries and are included in `make check`/CI using Node.js 26 for both the built-in test runner and helper subprocesses. No npm packages or live containers are needed. All-day/long-run work is deferred until core compatibility matures; the existing fifteen-minute checks remain optional evidence, not the next development prerequisite.

## Editor HTTP forwarding

### Compose service across a gateway restart

With the [Compose editor prerequisites](#compose-workspace-in-vs-code), prepare a fresh checkout and use the manifest path it prints.

```sh
node examples/devcontainers/verify-ide.mjs prepare --compose --forward
node examples/devcontainers/verify-ide-api.mjs run /private/tmp/dockair-ide-SESSION/session.json
```

The disposable app runs its HTTP listener on guest loopback alongside the Python workload. Its Dev Container configuration requests the same local port through `forwardPorts`. The fixture disables automatic port discovery and removes the app's Docker port bindings. It checks Mac and guest responses before and after an eight-second private gateway outage. Each check writes a fresh response body, and the listener supplies a process-lifetime identifier. The runner closes its own VS Code window and keeps its evidence in the printed session directory.

### Observe the Ports view

Prepare a separate session with the optional forwarding fixture:

```sh
DOCKAIR_IDE_FORWARD=1 node examples/devcontainers/verify-ide.mjs prepare
```

It adds `forwardPorts: [8123]` and a port label only to the disposable configuration. After CLI startup it installs Alpine's `busybox-extras` and starts an HTTP service bound to **guest loopback** with a unique response. Launch Code with the printed isolated arguments and select **Reopen in Container**. Open Code's **Ports** view and observe the local address assigned to guest port 8123. For an observed `localhost:8123` tunnel:

```sh
node examples/devcontainers/verify-ide.mjs forward-check /private/tmp/dockair-ide-SESSION/session.json 8123 --editor-forwarded
```

The flag confirms the operator inspected the Ports row; the helper does not read the UI. It independently compares guest-loopback and host-localhost HTTP responses, verifies the unchanged guest and requires an empty Docker port-publication map. A passing result records `forwarding.verifiedAt` and the observed local port. A failed check clears that forwarding result. Close the isolated client and run normal `cleanup`. This manual check records the port displayed in Code. The Compose case above verifies forwarding across a gateway restart. The [Node.js debugger check](#attach-the-nodejs-debugger) uses a guest-local debugger connection.

## Forward PostgreSQL from a sibling Compose service

Set `"forwardPorts": ["db:5432"]` in the app's `devcontainer.json` to reach PostgreSQL from the Mac while the workspace is open in VS Code. The app and database share a Compose network. Neither service needs a published port.

The verifier requires an available Mac loopback port 5432, `psql` on the Mac's `PATH`, and locally cached `mcr.microsoft.com/devcontainers/base:alpine3.22` and `postgres:17.6-alpine` images. It uses the installed Dev Containers extension in a disposable VS Code profile. Pass the manifest printed by the first command to the second.

```sh
node examples/devcontainers/verify-ide.mjs prepare --compose --forward-db
node examples/devcontainers/verify-ide-api.mjs run /private/tmp/dockair-ide-SESSION/session.json
```

On November 28, 2026, VS Code 1.148.0 and Dev Containers 0.469.0 forwarded `127.0.0.1:5432` to the database on stock Apple Container 1.7.1. Mac `psql` 19.0 authenticated with SCRAM-SHA-256 and committed a row. After the eight-second private gateway outage, a fresh Mac connection read that row and committed another. A separate Unix-socket query inside PostgreSQL confirmed both rows. The editor process, app and database container IDs, database boot ID and PostgreSQL cluster identifier matched across the restart. Both guests had empty port bindings. The Mac port refused connections before Code opened and after it closed. The runner retains the two receipts in `composeEditor.forwardedDatabase` in the session manifest.

## Repeat the verification

```sh
npm ci --prefix examples/devcontainers --ignore-scripts
container system start
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_DEVCONTAINERS=1 \
  make check FILTER=nativeDevContainersCLI
```

For the build, registry and UID-control scenarios, also start Apple's builder and enable build verification. Run the expensive native scenarios sequentially when collecting individual evidence:

```sh
container builder start
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_DEVCONTAINERS=1 DOCKAIR_TEST_BUILD=1 \
  make check FILTER=nativeDevContainersBuild
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_DEVCONTAINERS=1 DOCKAIR_TEST_BUILD=1 \
  make check FILTER=nativeDevContainersRegistry
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_DEVCONTAINERS=1 DOCKAIR_TEST_BUILD=1 \
  make check FILTER=nativeDevContainersUIDImageStore
```

Normal `make check` skips these native tests and does not require the Node package. Docker CLI and `docker-buildx` must be on `PATH` for builds. The harness installs a Buildx symlink in its isolated Docker configuration.

To use the example with your gateway:

```sh
./bin/dockair start
eval "$(./bin/dockair env)"
examples/devcontainers/node_modules/.bin/devcontainer up --workspace-folder examples/devcontainers
examples/devcontainers/node_modules/.bin/devcontainer exec --workspace-folder examples/devcontainers sh -c 'pwd; uname -m'
```

The `up` result includes the container ID for later `docker stop` or `docker rm --force --volumes`. The example's lifecycle commands append `.created-proof` and `.started-proof` in its workspace.

## Limits

Host binds accept `cached` and `delegated` in structured mounts and short `-v` syntax. Explicit `consistent` and structured `default` return HTTP 501. A guest can briefly see stale names after a host rename or atomic save. Named volumes do not accept these bind hints. The workspace fixture checks file contents with reads. The opt-in guest mirror has separate Linux inotify coverage. [Workspace measurements](#workspace-consistency-on-stock-apple-container) · [Guest watcher](../guest/README.md)

Host-backed workspace binds do not provide arbitrary Linux ownership changes. The default workspace examples use root. The non-root Compose editor case runs tasks and writes the bind mount as the host-matched developer user. The separate UID scenario verifies non-root workspace writes with the rewritten host UID and the CLI's group-collision behavior; it does not establish arbitrary ownership changes. New anonymous and opt-in named [ext4 volumes](LINUX_VOLUMES.md) provide separate Linux storage semantics. Published-image and local-base UID rewrites pass, including the forced CLI Linux-host branch. Buildx's Docker and remote driver workflows are documented in [BUILDKIT.md](BUILDKIT.md). A separate root IDE session verifies one loopback HTTP tunnel through Code's Ports view. The Compose editor case also verifies HTTP forwarding after a gateway restart. The [remote formatter case](#format-javascript-with-a-remote-workspace-extension) verifies gallery installation and activation for Prettier 12.4.0. Other marketplace extensions and GUI integrations need separate coverage. The default login shell probe has [non-root CLI coverage](#use-the-remote-users-login-profile).

The workflow follows the [official CLI](https://github.com/devcontainers/cli/tree/v0.89.0), the [v2 Feature specification](https://github.com/devcontainers/spec/blob/main/docs/specs/devcontainer-features.md) and its [startup/build path](https://github.com/devcontainers/cli/blob/v0.89.0/src/spec-node/singleContainer.ts). DockAir's [compatibility contract](COMPATIBILITY.md) applies to every generated Docker request.

# Buildx through Apple's native BuildKit

DockAir 0.21 supports Buildx's **Docker driver** through its ordinary Docker HTTP socket, and the **remote driver** through a separate private socket. Apple's builder owns the BuildKit daemon and cache in both cases. The 1.7.1 Swift package defaults to `ghcr.io/apple/container-builder-shim/builder:0.13.3`; DockAir replaces only the unversioned `builder:0.0.0` default with that pin and keeps any other configured image.

## Docker driver: build and load through one socket

```sh
container system start
./bin/dockair start
eval "$(./bin/dockair env)"
docker buildx build -t my-app:dev .
DOCKER_BUILDKIT=1 docker build -t my-app:dev .
docker image inspect my-app:dev
```

The default Docker driver supports a persistent `RUN --mount=type=cache` on the
managed Apple builder. On Apple Container 1.7.1, three arm64 multi-stage
builds ran with networking disabled for their `RUN` steps and exported a local
proof file each. The first build wrote a random UUID into a fresh cache mount.
A different cache ID was empty. A third build using the original ID recovered
the exact UUID. The test changed the instructions between builds so that each
step ran. It finished in 8.751 s and returned the builder to its original
stopped state. To repeat on a configured builder with `alpine:3.22` cached:

```sh
DOCKAIR_TEST_BUILDX_CACHE_MOUNT=1 make test-native FILTER=nativeDockerDriverReusesCacheMount
```

`POST /grpc` and `POST /session` start Apple's builder when it is not serving, as `container build` does. Buildx selects its default driver by probing `/grpc`, and when that fails it silently falls back to a `docker-container` builder: `buildx_buildkit_default` from `moby/buildkit:buildx-stable-1`, privileged, `unless-stopped`, with the volume `buildx_buildkit_default_state` at `/var/lib/buildkit` (a 64 GB sparse disk that grows with its cache). DockAir refuses exactly that container with `503`, naming why Apple's builder last failed to start and how to start it; Buildx shows the message. A builder created on purpose with `docker buildx create --driver docker-container` is named `buildx_buildkit_<name>0` and runs normally. The cases that return `503` below are where the fallback can appear. A stopped builder is started as it is, keeping its resources, DNS, environment and cache: `container builder start` would delete and recreate it when those differ from its defaults. That command runs only when no builder exists. A stopped builder that forwards an SSH agent is not started (`503`), because the agent belongs to whoever runs `container builder start`. A stopping builder also returns `503`. Concurrent requests share one start, and DockAir waits up to 60 seconds for `buildctl debug info` to succeed. `docker buildx ls` stops waiting after its own status timeout, so it may show the fallback driver once while a cold builder boots.

Use the Docker driver associated with the selected Docker context. Pass `--builder` with that context's name if another builder is selected. When targeting a socket through `DOCKER_HOST`, use `--builder default`. No separate `dockair buildkit` process or remote-builder registration is needed. Set `DOCKER_BUILDKIT=1` for the `docker build` alias: DockAir retains `Builder-Version: 1` because older builder-v2 REST clients remain unsupported.

`POST /grpc` and `POST /session` upgrade to HTTP/2. DockAir forwards build contexts, secret services and ordinary RPCs through native `buildctl dial-stdio`. For an engine image load, DockAir translates Buildx's `moby` exporter to the worker's OCI exporter and receives its tar through the reverse session. The ordinary image-import path validates the archive and returns the native descriptor after installing the image. DockAir rewrites each `Control.Solve` (local bases and the exporter) before forwarding it, which takes longer on a loaded host, and BuildKit registers the build only after that Solve has resolved its session and exporters. A `Control.Status` request or an `LLBBridge` call for a build that is not registered yet fails with `no such job`; BuildKit waits only a few seconds for the job. DockAir therefore holds a Status, and any unary bridge call carrying `buildkit-controlapi-buildid`, until the matching Solve has been forwarded or has failed, then retries it every 250 ms while that Solve is still running if BuildKit answers `no such job` before any response data. A request whose Solve never reaches this gateway is forwarded after ten seconds. `ExecProcess` streams are not retried. Tagged builds load by default; `--load` has the same behavior. For a build with several `-t` options, DockAir imports the image and installs the other names from the exact descriptor returned by that import. Apple reads the existing local blobs for each extra name. With an explicit file, directory or cache-only output, the client receives the requested result without installing a native image.

Apple may wrap an imported manifest in an index. Build responses use the descriptor returned by the native import, so `--iidfile`, the metadata file's `containerimage.digest` and `docker image inspect` identify the same stored image. An existing two-platform OCI index keeps its original root digest. Buildx receives the native image ID through its image-digest field. The adapter streams context and secret payloads directly between the client and worker.

The verified matrix uses Docker CLI **29.8.2**, Buildx **0.37.2**, and Apple Container **1.3.1** (this manual matrix was not re-run on 1.6.0 or 1.7.1; the native `nativeBuildKitSessions` test passed on both): inspection, a fresh single-platform tagged build with `COPY` and a required secret mount, automatic loading, `DOCKER_BUILDKIT=1 docker build --load`, exact output from running both images, `--iidfile` inspection, local output, and a derived image from a freshly loaded local-only base. The local-base case checks inherited environment and files, and a same-named Dockerfile stage. It runs alongside all existing remote-driver checks.

Repository-qualified digest references (`repository@sha256:…` or `repository:tag@sha256:…`) can use that same read-only native image session even when no local tag exists. The explicit digest must equal the native image's stored root descriptor: an index is never substituted for a different manifest digest. Digest-qualified records provide only exact pinned aliases, not a mutable tag or implicit `latest`. Missing image records, malformed digest references and digest mismatches leave normal BuildKit resolution in place. The Docker driver's digest-only path passed a native Buildx test on Apple Container 1.7.1. [Digest-only base and tar export](#digest-only-local-base-and-tar-export)

The Docker adapter permits 32 combined control/session connections per gateway and 128 active inbound RPC streams per connection. Duplicate reverse-session IDs are refused. NIO manages HTTP/2 flow control; raw byte queues and RPC queues are bounded. Each link permits at most 16,384 control frames per 30 seconds to accommodate gRPC bandwidth probes during large transfers. Responses wait for queued final frames to drain before closing their streams. Adapted control messages are limited to 16 MiB; reverse-session/file-transfer messages to 4 MiB. Compressed messages that require adaptation return an explicit unsupported error. Image tar bytes are spooled to a private file of at most 32 GiB, never buffered in memory, and memory-mapped into the shared validation/import path, which writes each entry from the mapped bytes (a 738 MB image peaked at 14 MiB physical footprint); the timeout limits below apply. Cancellation and disconnects close transports and await active imports before releasing their staging. They do not roll back imports or tag changes.

Tagged images and exact-root digest-qualified references in Apple's native store can supply `FROM` through a read-only OCI reverse-session store. Bare `sha256:…` image-ID sources remain outside this slice. Escaped, anchored source policies redirect image references without replacing Dockerfile stages. The adapter handles modern Buildx's nested LLBBridge requests and preloads reachable metadata so cached worker manifests can request their layers directly. Explicit pull mode and existing Control source policies bypass injection. These image-source rules apply to the Docker driver; the raw remote proxy remains transparent. The managed Docker driver passed SSH agent forwarding and authenticated private-registry `FROM` checks. General build history, debugging and other clients remain unverified. Legacy `POST /build?version=2` is still unsupported; modern Buildx uses the upgraded gRPC API instead. The Dev Containers task-2 controls also observed cold large-image Docker-driver builds losing their streams during registry layer downloads; the same template/Feature passed after an independent native build populated the shared cache. Version 0.19 fixes premature stream closure and bounded gRPC control-frame handling. A fresh Ubuntu Dev Container base downloaded 155.71 MB and 74.30 MB layers and completed a local-output proof; the UID workflow also transfers the larger Alpine base. This does not certify every image or registry; see the [experiment ledger](VERIFICATION.md).

Classic Docker API builds preserve an existing native builder's CPU/memory, managed color environment and SSH mode, avoiding replacement when the gateway inherits different terminal settings. A missing agent for an SSH-enabled builder fails explicitly. Do not reconfigure or stop the shared builder while builds are active; direct native CLI invocations still follow Apple's own configuration reconciliation.

## Build or load a two-platform image through the Docker driver

Start Apple Container and DockAir as above. These commands use a Docker context named `dockair` that points to the gateway socket. Run them in a Dockerfile build context with source artifacts and base images for both `linux/arm64` and `linux/amd64`. Running an amd64 binary on Apple Silicon requires Rosetta. [Docker context setup](../README.md#quick-start-without-installing)

```sh
docker --context dockair buildx inspect dockair
docker --context dockair buildx build --builder dockair \
  --platform linux/arm64,linux/amd64 -t my-app:dev \
  --output type=oci,dest=../my-app.oci.tar .
docker --context dockair buildx build --builder dockair \
  --platform linux/arm64,linux/amd64 -t my-app:dev --load \
  --iidfile ../my-app.iid --metadata-file ../my-app.metadata.json .
docker --context dockair image inspect "$(cat ../my-app.iid)"
```

The first build writes a self-contained OCI archive at the requested path. The second installs the index under `my-app:dev` in Apple's image store. A tagged build with no explicit output also loads the index. Run an image with an entrypoint using `docker --context dockair run --rm --pull=never --platform linux/amd64 my-app:dev` or select `linux/arm64`. Using `--pull=never` keeps this check local.

On this Apple Silicon Mac, ordinary `docker buildx build --platform linux/arm64,linux/amd64`
executed a Dockerfile `RUN` on both architectures. The stock managed builder
had Rosetta enabled. `docker buildx inspect` reported `Driver: docker` and
advertised only `linux/arm64`. Each target-specific executable reported its
own architecture and generated a distinct UUID during the build. With the
two executables in the context and `FROM scratch`, the build required no
registry access. Buildx loaded both variants under one tag. A subsequent
`docker run --pull=never --platform` for each variant returned its original
build UUID and reported `aarch64` or `x86_64` respectively. The build, load,
two runs and cleanup passed in 9.616 seconds. The existing managed builder
returned to its original stopped state with its configuration intact.

The gateway's `/info` reports `Driver=apple-container`. Its `DriverStatus` includes the Buildx feature marker `driver-type=io.containerd.snapshotter.v1` for multi-platform loading and identifies the store as `Apple Container (DockAir Buildx adapter)`. Apple's builder handles the solve, and Apple Container owns the installed image.

| Output or option | Scope and verification |
| --- | --- |
| `type=oci,dest=…` | Native Docker-driver verification checked the index, both manifest/config digests and both executables in the client archive. File-only export left the image store untouched. |
| Tagged default or `--load` | Both ran the arm64 and amd64 executables from the loaded index. The default retained a provenance attestation for each platform. Explicit `--load --provenance=false` preserved both tags and the native index digest in `--iidfile` and `--metadata-file`. |
| Filesystem and Docker-archive outputs | Docker-driver native checks cover `type=local` and `type=tar`. Buildx can request a single-platform `type=docker,dest=…` file through the same worker session. Adapter tests cover routing a native load alongside file outputs. |
| Cache | The managed Docker driver exported and imported an authenticated `type=registry` cache on guest loopback. A separate remote-driver test verified registry cache transfer over HTTPS between independent workers. Remote workers also support the verified `type=local` cache workflow. |
| Publishing | `--push` publishes all named tags and loads the image into Apple's store by default. `type=image,push=true,store=false` publishes without a local tag and can accompany `local` or `tar` filesystem outputs. An additional OCI or Docker image archive can overwrite the registry metadata and is rejected with `store=false`. The Docker driver also rejects push-by-digest, `unpack=true` and additional engine-image exporters. |

The Docker-driver check requires a configured Apple builder, Go, Python 3, Docker with Buildx, Rosetta and an idle Apple runtime.

```sh
DOCKAIR_TEST_DOCKER_DRIVER_INDEX=1 make test-native FILTER=nativeDockerDriverMultiPlatformBuildExportAndLoad
DOCKAIR_TEST_DOCKER_DRIVER_RUN=1 make test-native FILTER=nativeDockerDriverExecutesBothPlatformBuildSteps
```

The native run on November 22, 2026 passed in 18.883 seconds. It built a scratch image without registry access, checked both executables and their provenance subjects, and ran each installed index on arm64 and amd64. Cleanup restored the stopped builder, 40 image reference/digest pairs, one network and zero volumes. [Native test](../Tests/DockAirCoreTests/NativeDockerDriverMultiPlatformTests.swift)

## Publish from the Docker driver

Set `IMAGE` to a tagged repository you can write. The registry must be reachable from Apple's BuildKit worker. For private repositories, the selected Docker CLI configuration or its credential helper supplies authentication through the Buildx session.

```sh
docker --context dockair buildx build --builder dockair \
  --platform linux/arm64,linux/amd64 -t "$IMAGE" --push \
  --iidfile ../published.iid --metadata-file ../published.json .
docker --context dockair image inspect "$IMAGE"
```

The worker publishes the registry manifest or index, including its configured attestations. DockAir imports the companion OCI output into Apple's store. The command succeeds after the local import and registry publication both finish. The IID and `containerimage.digest` identify the published descriptor. Apple can wrap a single-platform manifest in a local index, in which case the stored image has its own digest. A registry rejection fails the build and can leave its local tag in place. With multiple tags, a later registry rejection can follow an earlier successful publication.

Buildx checks the worker's snapshotter label to choose who publishes. On the stock worker its `DirectPush` feature is enabled. The gateway forwards the Buildx session, and the worker's image exporter handles registry traffic. On older workers without that feature, Buildx invokes the Engine's image push after the solve. For a freshly built tag it keeps the local image digest. When the local image has a repository-digest alias, Buildx asks the Engine for the published tag's registry descriptor and uses its digest for `containerimage.digest`. DockAir implements this lookup through `GET /distribution/{name}/json`. The registry supplies the current digest, including when the tag has moved since the local image was loaded. [Buildx 0.39.1 post-push lookup](https://github.com/docker/buildx/blob/v0.39.1/build/build.go#L1314-L1336) Direct `docker image push` uses the Engine API independently. The managed Docker driver also preserved per-platform SPDX and SLSA attestations across `--load` and `docker image save`.

On November 22, 2026, the named Docker driver on Apple's managed worker passed the registry test in 26.771 seconds. An anonymous push reached the fixture and failed. After `docker login`, two published tags and both local tags shared the verified arm64/amd64 index. The test pulled each platform under a fresh name and ran its executable. It also verified per-platform SLSA subjects, the remote digest of a single-platform manifest, and a `store=false` result with no local tag. The worker communicated with a registry on its own HTTP loopback. The host's registry login, checks and pulls used a fixture-specific HTTPS endpoint. [Native test and isolated registry setup](../Tests/DockAirCoreTests/NativeDockerDriverMultiPlatformTests.swift)

A separate native run verified TLS from the worker in 3.305 seconds through the Buildx **remote driver**. On a disposable Apple worker with BuildKit 0.34.1, the wrong CA produced a certificate error and the registry returned 404 for that tag. With the fixture CA configured for the registry authority and HTTP and insecure mode disabled, authenticated `--push` succeeded. Buildx metadata, the registry digest header and the hash of the downloaded manifest matched. The shared builder and macOS trust settings kept their original configuration.

```sh
DOCKAIR_TEST_DOCKER_DRIVER_PUSH=1 make test-native FILTER=nativeDockerDriverMultiPlatformRegistryPush
DOCKAIR_TEST_BUILDX_REGISTRY_TLS=1 make test-native FILTER=nativeBuildxPublishesWithWorkerScopedRegistryTLS
```

### Verify an SBOM for each platform

The managed Docker driver passed `docker buildx build --load --sbom=true
--provenance=true` for `linux/amd64` and `linux/arm64`. To verify this
locally, start the Apple service with its managed builder configured and
allow the worker to resolve Docker's public BuildKit Syft scanner.

```sh
DOCKAIR_TEST_DOCKER_DRIVER_SBOM=1 make test-native FILTER=nativeDockerDriverLoadsScannerSBOMForBothPlatforms
DOCKAIR_TEST_COMPOSE_BUILD_ATTESTATIONS=1 make test-native FILTER=nativeDockAirComposeBuildAttestsBothPlatforms
```

The scratch image included a different installed npm package for each
architecture. The test saved the loaded tag with `docker image save` and
verified the OCI descriptors and in-toto statements against the actual bytes.
Syft 1.51.0 reported the matching package and version on each platform. Each
SPDX report and SLSA provenance statement named its own image manifest as
subject. The image store and builder returned to their starting state in the
12.677-second native run. A named `dockair compose build app` with `sbom: true`
and `provenance: mode=max` passed the same archive checks for both platforms.
[Named Compose build results](VERIFICATION.md#build-a-named-compose-service-for-arm64-and-amd64) · [Native test](../Tests/DockAirCoreTests/NativeDockerDriverSBOMTests.swift)

### Inspect a remote tag or digest

Docker SDK for Python can inspect an image through DockAir before pulling it. With DockAir selected and the registry credentials configured for the Docker client, `docker.from_env().images.get_registry_data(name).attrs` returns the root descriptor and available platforms. For a manifest list DockAir reads the platform entries from the index. For a single-platform image it reads its config. The image layers stay on the registry. A missing or unreadable platform config leaves the returned platform list empty.

The gateway accepts registry metadata documents up to 8 MiB. The stock client reports registry denial, missing manifests and rate limiting as HTTP 401/403, 404 and 429 respectively. With opt-in ORAS token credentials, an unsuccessful ORAS manifest lookup produces a generic HTTP 502. The gateway keeps ORAS stderr out of the response because it can contain registry-supplied text.

On November 22 the signed release passed the private HTTPS fixture with both Basic and Bearer challenges on stock Apple Container 1.7.1. An anonymous lookup was denied, and credentials scoped to a different host were rejected before a registry request. The Docker SDK returned the index's two platforms, the single manifest's platform and the new digest after a tag moved. The original digest pin still returned the original index. The registry log showed a config read and zero layer downloads. The gateway had no local tag after inspection.

The earlier binary returned HTTP 502 for a valid 4,194,844-byte OCI index. The signed release with the 8 MiB buffer returned its exact digest, size and platforms under both challenges. The transcripts are `metadata-limit-control.log` and `metadata-limit-verified.log` under `.build/temp/developer-shared-bridge-Q2EcImAB/`.

Use the Docker SDK interpreter from the [Python example](../examples/testcontainers-python/pyproject.toml), Go with the fixture dependencies cached, and a built DockAir binary on a running Apple Container service.

```sh
python3 scripts/verify-registry-credentials.py --dockair ./bin/dockair \
  --distribution-sdk examples/testcontainers-python/.venv/bin/python --challenge both
```

This exercises the Engine lookup used by the Buildx fallback. The stock managed worker advertises direct push. A complete Buildx fallback run requires a worker that omits the snapshotter capability label. [Buildx capability detection](https://github.com/docker/buildx/blob/v0.39.1/driver/docker/driver.go#L85-L102)

## Separate bounded native acceptance

`nativeCommitOnBuildOrderedOnce` now verifies an owned stopped-container commit with ordered `ONBUILD` instructions, exact image-inspect metadata, a Docker-driver child build that executes them as `AB`, an empty consumed trigger list on the child, and the child's exact output. It requires `DOCKAIR_TEST_RUNTIME`, `DOCKAIR_TEST_BUILD=1`, `DOCKAIR_TEST_ONBUILD=1`, an already-running builder and cached Alpine/infrastructure images. Source/child containers run network-isolated. Cleanup drains the private gateway and verifies ownership before deleting test containers or untagging exact test image references with GC disabled; the full SDK inventory must match its baseline.

The separate [Compose Watch rebuild fixture](../examples/compose-rebuild/README.md) proves one watched build-input edit replaces only the app while PostgreSQL/Redis identities and seeded data survive. Both cases passed on Apple Container 1.7.1, Docker 29.9.3 and Buildx 0.39.0; the Watch case used Compose 5.7.1 and Bun 1.4.4. They write the shared builder cache, leave the builder running, and do not extend the build-free Phase 2 profile or certify the full native build matrix. See [the verification record](VERIFICATION.md).

## Remote driver

The [Buildx remote driver](https://docs.docker.com/build/builders/drivers/remote/) retains a transparent connection through native exec, including BuildKit's bidirectional session traffic. Its output and capability behavior are independent of the Docker adapter.

## Start the endpoint

```sh
container system start
container builder start
./bin/dockair buildkit
```

The proxy runs in the foreground. In another terminal, register the endpoint:

```sh
docker buildx create --name dockair-native --driver remote \
  "unix://$HOME/.dockair/buildkit.sock"
docker buildx inspect dockair-native --bootstrap
```

Pass `--builder dockair-native` for each build. These commands do not select a new global Docker context or default builder. If the builder name already exists, reuse it.

The default socket is `$DOCKAIR_HOME/buildkit.sock` or `~/.dockair/buildkit.sock`. Override it with `DOCKAIR_BUILDKIT_SOCKET` or `dockair buildkit --socket /absolute/private/path/buildkit.sock`. `DOCKAIR_SOCKET` selects the Docker HTTP endpoint and has no effect here. The Docker HTTP gateway need not be running to use this BuildKit endpoint.

Use Ctrl-C to stop the proxy. Existing clients disconnect; Apple's builder and cache remain available. Reopen the same socket to reconnect subsequent builds. Native builder configuration and lifecycle remain under `container builder`.

## Build and load an image

```sh
./bin/dockair start
eval "$(./bin/dockair env)"
docker buildx build --builder dockair-native --load -t my-app:dev .
docker image inspect my-app:dev
```

`--load` sends the Docker exporter archive to `POST /images/load` on the selected Docker endpoint. DockAir validates and imports it into Apple's shared image store. The Docker HTTP gateway and the separate BuildKit proxy must both be running. No global Docker context change is required; `dockair env` selects the HTTP endpoint in the current shell.

To load images by default, register a remote builder with that option:

```sh
docker buildx create --name dockair-native-auto --driver remote \
  --driver-opt default-load=true "unix://$HOME/.dockair/buildkit.sock"
docker buildx build --builder dockair-native-auto -t my-app:dev .
```

An explicit local/OCI exporter still writes to its requested destination. Without `--load`, an output option or `default-load=true`, results stay in BuildKit's cache.

OCI export and later import also work:

```sh
docker buildx build --builder dockair-native -t my-app:dev \
  --output type=oci,dest=./my-app.oci.tar .
docker image load --input ./my-app.oci.tar
```

The load route supports OCI-layout tar/gzip archives, including BuildKit's Docker export, and `quiet`. Classic Docker archives containing only `manifest.json` are converted for `docker load` (see [the compatibility notes](COMPATIBILITY.md)); the Docker v1 `repositories` format, platform selection and other query options return explicit unsupported errors. Native loading validates the image graph and digests; filesystem layers are unpacked when needed for a container. Imports can update existing tags in the shared native store. Import is not a transaction across multiple images, and a client disconnect does not guarantee rollback.

## Contexts, secrets and file output

```sh
docker buildx build --builder dockair-native \
  --secret id=token,src=./token.txt \
  --output type=local,dest=./build-output .
```

The Dockerfile can consume the secret using `RUN --mount=type=secret,id=token,required=true ...`. Buildx sends the context and secret through its session; the proxy does not write session payloads to staging files. Build instructions and BuildKit determine what becomes part of the output or cache.

Native coverage checks Buildx inspection, a fresh Alpine build with `COPY` and a required secret mount, exact local-export content, OCI export and Docker CLI import, explicit `--load`, and `default-load=true`. Both loaded build results run as real containers and return the expected file content. Isolated remote-driver tests below cover cache mounts, a two-platform local export, and cache transfer through either a host directory or a private HTTPS registry. The managed Docker driver passed the SSH agent and authenticated base image checks below. `dockair build` remains available for Apple's native CLI options.

## Build from a private base image

Select the DockAir socket with `eval "$(dockair env)"`. Log in with the Docker configuration you use for the build. The worker must be able to reach the registry and trust its certificate. For a Dockerfile that accepts `ARG BASE` before `FROM ${BASE}`, the Docker-driver command is

```sh
docker login registry.example.com
docker buildx build --builder default --pull \
  --build-arg BASE=registry.example.com/team/base:dev -t my-app:dev .
```

The managed-worker test seeded a disposable registry with a unique filesystem layer. An anonymous build was denied. After login with a private Docker credential helper, the registry observed an authenticated request for that layer. Both a tag and a manifest digest produced the expected files. Docker login used certificate-verified HTTPS on the Mac. The managed worker used HTTP on its own guest loopback. Live private Docker Hub, GHCR and ECR accounts still need separate verification.

With `bin/dockair` built, Apple Container running, a configured Apple builder, Go and the registry fixture dependencies cached, repeat the managed case with

```sh
DOCKAIR_TEST_DOCKER_DRIVER_PRIVATE_FROM=1 make test-native FILTER=nativeDockerDriverBuildsFromAuthenticatedRegistry
```

The remote-driver case used a registry on a separate VM on an internal network. One worker published a private base and was deleted. A fresh worker with the registry CA rejected an invalid credential, then built `FROM` the base with the correct credential. The registry recorded the authenticated layer download over HTTPS, and the local export contained the exact bytes published by the first worker. The two-worker case also checks registry cache transfer. [Command and prerequisites](#share-a-build-cache-through-a-private-registry)

## Forward an SSH agent into a build step

With the DockAir socket selected through `DOCKER_HOST`, pass the socket for the agent you want this build to use.

```sh
docker buildx build --builder default --ssh project="$SSH_AUTH_SOCK" -t my-app:dev .
```

In the Dockerfile, give the consuming instruction the same agent ID, for example `RUN --mount=type=ssh,id=project,required=true git fetch origin`. The build stage needs the SSH client and host keys for the Git server. The native verification used the managed Docker driver, a disposable Ed25519 key and a fresh challenge. A network-disabled `RUN` signed the challenge through the agent and the Mac verified the exported signature. Omitting `--ssh` made the required step fail. The following `RUN` checked that the socket and its environment variable had disappeared.

To repeat the check, start Apple Container with a configured managed builder. The test uses the cached `mcr.microsoft.com/devcontainers/base:alpine3.22` image for its SSH client.

```sh
DOCKAIR_TEST_BUILDX_SSH=1 make test-native FILTER=nativeBuildxForwardsDisposableSSHAgent
```

## Digest-only local base and tar export

On 2026-11-22, Buildx 0.39.1's Docker driver built from an image whose only
native reference was `127.0.0.1:1/<repository>@sha256:<digest>`. The fixture
loaded two unique layers, created the digest reference, removed its temporary
tag and checked the remaining native key. An explicit `--pull` failed with a
refused registry connection. A normal solve used the local base and exported a
root filesystem tar. Its three entries matched the expected bytes for a file
from the first layer, an overwrite from the second layer and a file copied from
the build context. The fixture removed its image references afterward.

To write a root filesystem and load a tagged image in the same Docker-driver build, specify both outputs.

```sh
docker buildx build -t my-app:dev --output type=image --output type=tar,dest=./rootfs.tar .
```

Use `--output type=local,dest=./rootfs` for a directory. In both cases, `docker image inspect my-app:dev` exposes the ordered diff IDs in `RootFS.Layers`.

With Apple Container running, use the following command to repeat the test.
The normal Docker driver may start the shared Apple builder. The recorded
run restored the builder to its original stopped state after verification.

```sh
DOCKAIR_TEST_RUNTIME=1 DOCKAIR_TEST_BUILDX_DIGEST=1 make test FILTER=nativeDockerBuildxDigestOnlyBaseAndTarExport
```

The initial digest-only tar case passed in 6.648 seconds. The expanded case passed in 11.970 seconds on 2026-11-22. It placed the image exporter last for tar output and first for directory output, verified the three files for both destinations, matched each build receipt to the loaded image ID and checked both inherited layer diff IDs. A run uses the shared builder and may start it. This verification restored its original stopped state and retained its cache. The expanded log and Swift Testing report are `.build/temp/buildx-native-multiple.log` and `.build/temp/buildx-native-multiple-swift-testing.xml`.

## Isolated two-platform acceptance test

The opt-in `nativeTwoPlatformBuildExportAndExecute` case needs Go, Python 3, the Docker CLI, an active Apple Container runtime with Rosetta available, and the cached `ghcr.io/apple/container-builder-shim/builder:0.13.3` image. Run it when the native runtime is idle so its before/after inventory can identify any change.

```sh
DOCKAIR_TEST_RUNTIME=1 DOCKAIR_TEST_MULTIPLATFORM=1 make test FILTER=nativeTwoPlatformBuildExportAndExecute
```

The test cross-compiles static Linux executables for arm64 and amd64 on the host. One private networkless BuildKit worker builds a scratch OCI index using `COPY` and a per-platform `TARGETARCH`. Before loading the archive, the verifier checks each descriptor digest, platform configuration and executable's bytes and ELF machine type. The gateway then runs the index once per explicit platform and checks that the program reports its compiled architecture and the per-run marker. The test owns its worker cache and guards its containers and image references during cleanup.

On 2026-11-21 the test passed once in 10.228 seconds on Apple Silicon. The exported index was `sha256:724038a146811f9a07c7d71c1760cd014af23d064f55951a7d03db918f13a5e7`. Both platform executions returned the expected marker and architecture. Native container states, network IDs, volumes and image reference/digest pairs matched the baseline after cleanup. The local test log is `.build/temp/multiplatform-native-acceptance.log` and Swift Testing recorded one unskipped pass in `.build/temp/multiplatform-native-acceptance-swift-testing.xml`.

## Buildx remote cache transfer and foreign-architecture execution

### Run an amd64 Dockerfile step on Apple Silicon

`dockair buildkit --worker NAME` connects the remote socket to an existing Apple Container worker running `buildkitd`. The default worker is `buildkit`. A separate worker lets you enable Rosetta for projects that execute both `linux/arm64` and `linux/amd64` build steps. Use a distinct socket for each worker.

This example uses Rosetta, the cached Apple builder image and a networkless worker. It suits builds that bring their inputs in the context, such as a `FROM scratch` stage that copies and runs a binary for each target architecture.

```sh
container run --detach --name dockair-cross --platform linux/arm64 --rosetta \
  --network none --cpus 2 --memory 2g --cap-add ALL --tmpfs /run \
  --init-image ghcr.io/apple/containerization/vminit:0.54.0 --entrypoint /bin/sh \
  ghcr.io/apple/container-builder-shim/builder:0.13.3 -ec \
  'exec buildkitd --addr unix:///run/buildkit/buildkitd.sock --root /var/lib/dockair-buildkit --oci-worker=true --containerd-worker=false --oci-worker-snapshotter=native --oci-worker-net=host'
container exec dockair-cross buildctl debug info
```

When `buildctl debug info` reports the server version, start the proxy.

```sh
dockair buildkit --worker dockair-cross --socket "$HOME/.dockair/cross.sock"
```

Leave the proxy running. In a second terminal, register the socket once and select it for the build.

```sh
docker buildx create --name dockair-cross --driver remote "unix://$HOME/.dockair/cross.sock"
docker buildx inspect --bootstrap dockair-cross
docker buildx build --builder dockair-cross --platform linux/arm64,linux/amd64 \
  --output type=oci,dest=./app.oci.tar .
```

Ctrl-C stops the foreground proxy. `container stop dockair-cross` shuts down the worker and preserves its cache. To use it again, run `container start dockair-cross` and restart the proxy on the same socket. [Stock Apple Container build verification](VERIFICATION.md)

### Repeat the native check

```sh
DOCKAIR_TEST_RUNTIME=1 DOCKAIR_TEST_BUILDX_PLATFORM_RUN=1 make test FILTER=nativeRemoteBuildxCacheReuseAndCrossPlatformRun
```

This case uses Go, the Docker CLI with Buildx, Rosetta on Apple Silicon, the same cached builder image and the cached `ghcr.io/apple/containerization/vminit:0.54.0` init image. Set `DOCKAIR_INIT_IMAGE` to select another cached init image. Run it while the native runtime is idle. It creates a network-isolated arm64 worker with Rosetta enabled and registers a remote driver in a private Docker configuration. The cache-mount and platform builds change the input to the `RUN` instruction, forcing it to execute on each target.

On 2026-11-21 the native test passed once in 5.673 seconds. An arm64 `RUN --mount=type=cache` wrote a marker into a fresh cache. A second arm64 build read it. A third build targeting `linux/arm64,linux/amd64` exported separate proof files, each reporting the executing program's compiled architecture and the original marker. The worker was deleted and native inventories matched the baseline. The log is `.build/temp/remote-buildx-platform-run.log` and Swift Testing recorded the unskipped pass in `.build/temp/remote-buildx-platform-run-swift-testing.xml`.

The 2026-11-22 run also verified portable build-result caching. A networkless worker wrote a random UUID during a `RUN` step and exported the cache with `--cache-to type=local,mode=max,dest=./cache`. After deleting that worker and its private disk, a fresh worker imported the host directory with `--cache-from type=local,src=./cache` and returned the same UUID. A control with `--no-cache` produced a different UUID on the fresh worker. Both workers were removed and the native inventory matched its starting state. The combined test passed in 7.083 seconds. The local records are `.build/temp/buildx-native-portable-cache.log` and `.build/temp/buildx-native-portable-cache-swift-testing.xml`.

## Share a build cache through a private registry

Use a registry repository and tag dedicated to the cache. The exporting worker needs push access and the importing worker needs pull access. Both workers must be able to reach and trust the registry. Buildx gets credentials from the selected Docker client configuration.

```sh
docker buildx build --builder dockair-source \
  --cache-to "type=registry,ref=$CACHE_REF,mode=max" \
  --output type=local,dest=../first-result .
docker buildx build --builder dockair-fresh \
  --cache-from "type=registry,ref=$CACHE_REF" \
  --output type=local,dest=../fresh-result .
```

Here `CACHE_REF` is a complete registry reference such as `registry.example/team/project:buildcache`. The builder names stand for two registered Buildx remote endpoints. A registry cache tag stores BuildKit cache records and layer blobs. Keep it separate from the tag used to publish the runnable image.

```sh
DOCKAIR_TEST_BUILDX_REGISTRY_CACHE=1 make test-native FILTER=nativeBuildxImportsRegistryCacheOnFreshWorker
```

On 2026-11-22 this test passed in 11.355 seconds using Buildx 0.39.1 and two Apple BuildKit 0.34.1 workers. An anonymous registry request returned 401. An export with incorrect credentials failed and left the cache tag absent. With the test credentials, Buildx exported seven records and four layers over verified HTTPS. The test checked the manifest digest and the cache configuration blob against the registry bytes, then deleted the first worker and its disk. The fresh worker imported the cache and returned the exact UUID generated by the original `RUN`. A `--no-cache` build and a build after editing a `COPY` input each produced a different UUID. All 40 native image references and digests, the original stopped builder, one network and zero volumes matched the initial inventory. The local records are `.build/temp/buildx-registry-cache.9q4B7arH/retry.log` and `.build/temp/buildx-registry-cache.9q4B7arH/retry-swift-testing.xml`.

The standard Docker driver accepts the same `--cache-from` and `--cache-to` registry options. With the DockAir Docker context selected, omit `--builder` to use the context's managed worker. To reproduce its native acceptance, use a signed `bin/dockair` from `make build`, the Apple builder and init images listed above, and a running Apple service.

```sh
DOCKAIR_TEST_DOCKER_DRIVER_REGISTRY_CACHE=1 make test-native FILTER=nativeDockerDriverImportsAndExportsRegistryCache
```

On November 22, the managed Docker driver imported a cache seeded with a fresh networkless worker's build and returned the exact UUID that worker generated. After editing a `COPY` input, the managed worker executed a new `RUN` and published a seven-record, four-layer registry cache. The test fetched the manifest, configuration and every layer, checked their digests and sizes, and presented those exact bytes to the independent worker as an OCI cache layout. Its output matched the newly generated UUID. A `--no-cache` control produced a third UUID.

The 12.714 s test used Docker-config credentials for the registry on the managed guest's HTTP loopback. The verifier accessed that registry through a private, certificate-verified HTTPS listener on Mac loopback. Apple’s shared cache retains the fixture’s ordinary build entries. The test restored the original builder state and all 40 native image references and digests, one network and zero volumes. Receipts are in `.build/temp/docker-driver-registry-cache.Cfb24z/managed-retry.log` and `final-postflight.log` in the same directory.

## Resource and lifecycle limits

The socket is mode `0600` in a private directory. Access provides the full BuildKit API for Apple's shared builder, including its cache. It is intended for trusted local clients, like the Docker gateway socket.

DockAir permits 32 concurrent connections, bounds queued input, and applies backpressure in both directions. There is no total archive-size or fixed session-duration limit on this endpoint: BuildKit owns context processing, build execution and exporter behavior. The classic Docker build route retains its separate archive and timeout limits. Stopping the proxy cancels its exec transports and waits for cleanup; upstream XPC calls that ignore cancellation can delay completion. An independent native build is unaffected.

The HTTP image-load route spools uploads to a private file of at most 32 GiB (memory-mapped, unlinked once mapped, removed if the connection drops), caps expanded and repacked archives at 32 GiB, and accepts at most 100,000 tar entries. OCI control files are limited to 1 MiB each. Outer archive links, special entries, traversal, duplicate files and global PAX headers are rejected; unknown PAX and host metadata are dropped during repacking. Repacking and native import each have a five-minute deadline. Staging remains alive until native work finishes, including cancellation and gateway shutdown; cooperative XPC cancellation can delay cleanup. These image-load limits apply to `--load` and `default-load=true`, separately from the BuildKit socket's build/session limits.

For classic REST builds use `DOCKER_BUILDKIT=0 docker build`; builder-v2 `/build` remains unsupported. Modern Docker-driver builds use `/grpc` and `/session` as described above.

## Verification

```sh
make check
container builder start
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_BUILD=1 \
  make test FILTER=nativeBuildKitSessions
```

The native test isolates Docker configuration and builder registrations in a temporary directory, then removes its containers, imported image tags and registrations and stops both gateways. Apple's builder and build cache remain available.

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

`POST /grpc` and `POST /session` start Apple's builder when it is not serving, as `container build` does. Buildx selects its default driver by probing `/grpc`, and when that fails it silently falls back to a `docker-container` builder: `buildx_buildkit_default` from `moby/buildkit:buildx-stable-1`, privileged, `unless-stopped`, with the volume `buildx_buildkit_default_state` at `/var/lib/buildkit` (a 64 GB sparse disk that grows with its cache). DockAir refuses exactly that container with `503`, naming why Apple's builder last failed to start and how to start it; Buildx shows the message. A builder created on purpose with `docker buildx create --driver docker-container` is named `buildx_buildkit_<name>0` and runs normally. The cases that return `503` below are where the fallback can appear. A stopped builder is started as it is, keeping its resources, DNS, environment and cache: `container builder start` would delete and recreate it when those differ from its defaults. That command runs only when no builder exists. A stopped builder that forwards an SSH agent is not started (`503`), because the agent belongs to whoever runs `container builder start`. A stopping builder also returns `503`. Concurrent requests share one start, and DockAir waits up to 60 seconds for `buildctl debug info` to succeed. `docker buildx ls` stops waiting after its own status timeout, so it may show the fallback driver once while a cold builder boots.

Use the Docker driver associated with the selected Docker context. If another builder is selected, pass `--builder` with that context's name; the isolated native tests use `--builder default`. No separate `dockair buildkit` process or remote-builder registration is needed. Set `DOCKER_BUILDKIT=1` for the `docker build` alias: DockAir retains `Builder-Version: 1` because older builder-v2 REST clients remain unsupported.

`POST /grpc` and `POST /session` upgrade to HTTP/2. DockAir forwards build contexts, secret services and ordinary RPCs through native `buildctl dial-stdio`. The Docker driver's `moby` image exporter is translated to BuildKit's Docker archive exporter. DockAir receives its OCI-layout tar through the reverse session, validates it with the ordinary image-import path, and acknowledges completion only after native import and image readback succeed. DockAir rewrites each `Control.Solve` (local bases and the exporter) before forwarding it, which takes longer on a loaded host, and BuildKit registers the build only after that Solve has resolved its session and exporters. A `Control.Status` request or an `LLBBridge` call for a build that is not registered yet fails with `no such job`; BuildKit waits only a few seconds for the job. DockAir therefore holds a Status, and any unary bridge call carrying `buildkit-controlapi-buildid`, until the matching Solve has been forwarded or has failed, then retries it every 250 ms while that Solve is still running if BuildKit answers `no such job` before any response data. A request whose Solve never reaches this gateway is forwarded after ten seconds. `ExecProcess` streams are not retried. Tagged builds load by default; `--load` has the same behavior. The exporter writes one index descriptor per tag, so a build with several `-t` options is loaded one native image at a time and its other names are applied by tag, as for `docker load` (see the image-load entry in [COMPATIBILITY.md](COMPATIBILITY.md)). Explicit local and cache-only output do not request this image import.

Apple may wrap an imported manifest in an image index. Build responses therefore return the imported native descriptor and image ID, so `--iidfile` can be passed directly to `docker image inspect`. The classic engine configuration-digest alias is omitted. Local export still goes to the client's chosen directory; context and secret service payloads are not staged by the adapter.

The verified matrix uses Docker CLI **29.8.2**, Buildx **0.37.2**, and Apple Container **1.3.1** (this manual matrix was not re-run on 1.6.0 or 1.7.1; the native `nativeBuildKitSessions` test passed on both): inspection, a fresh single-platform tagged build with `COPY` and a required secret mount, automatic loading, `DOCKER_BUILDKIT=1 docker build --load`, exact output from running both images, `--iidfile` inspection, local output, and a derived image from a freshly loaded local-only base. The local-base case checks inherited environment and files, and a same-named Dockerfile stage. It runs alongside all existing remote-driver checks.

Repository-qualified digest references (`repository@sha256:…` or `repository:tag@sha256:…`) can use that same read-only native image session even when no local tag exists. The explicit digest must equal the native image's stored root descriptor: an index is never substituted for a different manifest digest. Digest-qualified records provide only exact pinned aliases, not a mutable tag or implicit `latest`. Missing image records, malformed digest references and digest mismatches leave normal BuildKit resolution in place. The new digest-only path has short policy and HTTP/2 fixture coverage; it has **not** had a fresh native Buildx run. The native tagged-base matrix above remains the live evidence boundary.

The Docker adapter permits 32 combined control/session connections per gateway and 128 active inbound RPC streams per connection. Duplicate reverse-session IDs are refused. NIO manages HTTP/2 flow control; raw byte queues and RPC queues are bounded. Each link permits at most 16,384 control frames per 30 seconds to accommodate gRPC bandwidth probes during large transfers. Responses wait for queued final frames to drain before closing their streams. Adapted control messages are limited to 16 MiB; reverse-session/file-transfer messages to 4 MiB. Compressed messages that require adaptation return an explicit unsupported error. Image tar bytes are spooled to a private file of at most 32 GiB, never buffered in memory, and memory-mapped into the shared validation/import path, which writes each entry from the mapped bytes (a 738 MB image peaked at 14 MiB physical footprint); the timeout limits below apply. Cancellation and disconnects close transports and await active imports before releasing their staging. They do not roll back imports or tag changes.

This is a defined Docker-driver slice, not a complete engine image store. Multiple exporters combined with automatic image loading, push/store/unpack exporter semantics, Docker-driver OCI/Docker file exporters, attestations, multiplatform images and external cache exports are not advertised. The worker's snapshotter capability label is filtered only on this Docker endpoint because Buildx interprets it as Docker-engine image-store support. Unrecognized `moby` exporter attributes are rejected. Tagged images and exact-root digest-qualified references in Apple's native store can supply `FROM` through a read-only OCI reverse-session store. Bare `sha256:…` image-ID sources remain outside this slice. Escaped, anchored source policies redirect image references without replacing Dockerfile stages. The adapter handles modern Buildx's nested LLBBridge requests and preloads reachable metadata so cached worker manifests can request their layers directly. Explicit pull mode and existing Control source policies bypass injection. These image-source rules apply to the Docker driver; the raw remote proxy remains transparent. SSH, private registry authentication, general build history/debugging and other clients remain unverified. Legacy `POST /build?version=2` is still unsupported; modern Buildx uses the upgraded gRPC API instead. The Dev Containers task-2 controls also observed cold large-image Docker-driver builds losing their streams during registry layer downloads; the same template/Feature passed after an independent native build populated the shared cache. Version 0.19 fixes premature stream closure and bounded gRPC control-frame handling. A fresh Ubuntu Dev Container base downloaded 155.71 MB and 74.30 MB layers and completed a local-output proof; the UID workflow also transfers the larger Alpine base. This does not certify every image or registry; see the [experiment ledger](VERIFICATION.md).

Classic Docker API builds preserve an existing native builder's CPU/memory, managed color environment and SSH mode, avoiding replacement when the gateway inherits different terminal settings. A missing agent for an SSH-enabled builder fails explicitly. Do not reconfigure or stop the shared builder while builds are active; direct native CLI invocations still follow Apple's own configuration reconciliation.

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

Native coverage checks Buildx inspection, a fresh Alpine build with `COPY` and a required secret mount, exact local-export content, OCI export and Docker CLI import, explicit `--load`, and `default-load=true`. Both loaded build results run as real containers and return the expected file content. SSH agents, private registry credentials, remote cache backends and multiplatform exports are not yet certified through this endpoint. `dockair build` remains available for Apple's native CLI options.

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

# Buildx through Apple's native BuildKit

DockAir exposes a private Unix socket for the [Buildx remote driver](https://docs.docker.com/build/builders/drivers/remote/). Apple's builder continues to own the BuildKit daemon and cache. DockAir forwards the connection through native exec using `buildctl dial-stdio`, including BuildKit's bidirectional session traffic. Version 0.10 adds image loading through the Docker HTTP gateway.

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

The load route supports OCI-layout tar/gzip archives, including BuildKit's Docker export, and `quiet`. Legacy Docker archives containing only `manifest.json` without `oci-layout`/`index.json`, platform selection and other query options return explicit unsupported errors. Native loading validates the image graph and digests; filesystem layers are unpacked when needed for a container. Imports can update existing tags in the shared native store. Import is not a transaction across multiple images, and a client disconnect does not guarantee rollback.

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

The HTTP image-load route buffers at most 512 MiB of uploaded archive bytes, caps expanded and repacked archives at 512 MiB, and accepts at most 100,000 tar entries. OCI control files are limited to 1 MiB each. Outer archive links, special entries, traversal, duplicate files and global PAX headers are rejected; unknown PAX and host metadata are dropped during repacking. Repacking and native import each have a five-minute deadline. Staging remains alive until native work finishes, including cancellation and gateway shutdown; cooperative XPC cancellation can delay cleanup. These image-load limits apply to `--load` and `default-load=true`, separately from the BuildKit socket's build/session limits.

Docker's default Buildx `docker` driver, `/grpc`, `/session`, and builder-v2 `/build` remain unsupported. Use the separate remote endpoint or `DOCKER_BUILDKIT=0 docker build`.

## Verification

```sh
make check
container builder start
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_BUILD=1 \
  make test FILTER=nativeBuildKitSessions
```

The native test isolates Docker configuration and builder registrations in a temporary directory, then removes its containers, imported image tags and registrations and stops both gateways. Apple's builder and build cache remain available.

## Remaining stopped-container copy work

Stopped-container archive transfer is a separate milestone. The pinned Apple 1.3.1 implementation can bootstrap a VM without starting its entrypoint, but that is not a safe drop-in transfer mechanism: bootstrap truncates the existing log, and API-server exit cleanup returns early for a snapshot already marked stopped. These are source observations in `RuntimeService.bootstrap`/`Bundle.createLogFile` and `ContainersService.handleContainerExit`; this milestone does not modify those upstream paths or enable stopped-container copying. Pre-start Testcontainers injection and Dev Containers verification remain open.

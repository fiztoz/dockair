# Buildx through Apple's native BuildKit

DockAir 0.9 adds a private Unix socket for the [Buildx remote driver](https://docs.docker.com/build/builders/drivers/remote/). Apple's builder continues to own the BuildKit daemon and cache. DockAir forwards the connection through native exec using `buildctl dial-stdio`, including BuildKit's bidirectional session traffic.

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

## Build and import an image

```sh
docker buildx build --builder dockair-native -t my-app:dev \
  --output type=oci,dest=./my-app.oci.tar .
container image load --input ./my-app.oci.tar

# With DockAir's Docker HTTP gateway running and selected:
docker image inspect my-app:dev
```

Buildx does not automatically add remote build results to the Apple image store. `--load` and `--driver-opt default-load=true` use Docker's image-load API, which DockAir does not implement yet. Use the OCI exporter and explicit import. With no output option, the result stays in BuildKit's cache.

## Contexts, secrets and file output

```sh
docker buildx build --builder dockair-native \
  --secret id=token,src=./token.txt \
  --output type=local,dest=./build-output .
```

The Dockerfile can consume the secret using `RUN --mount=type=secret,id=token,required=true ...`. Buildx sends the context and secret through its session; the proxy does not write session payloads to staging files. Build instructions and BuildKit determine what becomes part of the output or cache.

Native coverage checks Buildx inspection, a fresh Alpine build with `COPY` and a required secret mount, exact local-export content, an OCI archive export, and native image import with the requested tag. SSH agents, private registry credentials, remote cache backends and multiplatform exports are not yet certified through this endpoint. `dockair build` remains available for Apple's native CLI options.

## Resource and lifecycle limits

The socket is mode `0600` in a private directory. Access provides the full BuildKit API for Apple's shared builder, including its cache. It is intended for trusted local clients, like the Docker gateway socket.

DockAir permits 32 concurrent connections, bounds queued input, and applies backpressure in both directions. There is no total archive-size or fixed session-duration limit on this endpoint: BuildKit owns context processing, build execution and exporter behavior. The classic Docker build route retains its separate archive and timeout limits. Stopping the proxy cancels its exec transports and waits for cleanup; upstream XPC calls that ignore cancellation can delay completion. An independent native build is unaffected.

Docker's default Buildx `docker` driver, `/grpc`, `/session`, and builder-v2 `/build` remain unsupported. Use the separate remote endpoint or `DOCKER_BUILDKIT=0 docker build`.

## Verification

```sh
make check
container builder start
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_BUILD=1 \
  make test FILTER=nativeBuildKitSessions
```

The native test isolates Docker configuration and builder registration in a temporary directory, then removes that registration and stops its proxy. Apple's builder and build cache remain available.

## Remaining stopped-container copy work

Stopped-container archive transfer is a separate milestone. The pinned Apple 1.3.1 implementation can bootstrap a VM without starting its entrypoint, but that is not a safe drop-in transfer mechanism: bootstrap truncates the existing log, and API-server exit cleanup returns early for a snapshot already marked stopped. These are source observations in `RuntimeService.bootstrap`/`Bundle.createLogFile` and `ContainersService.handleContainerExit`; this milestone does not modify those upstream paths or enable stopped-container copying. Pre-start Testcontainers injection and Dev Containers verification remain open.

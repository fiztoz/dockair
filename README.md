# DockAir

A working Docker Engine API gateway for **Apple Container 1.3.x** on Apple Silicon. DockAir exposes a private Unix socket, translates supported Docker operations through Apple’s public Swift/XPC clients, and brokers named volumes as shared host directories.

This repository started as [research](docs/README.md). Version **0.2.2** implements the compatibility foundation and volume broker. The research's full Docker/Compose/Buildx parity, GPU proxy, guest filesystem agent and memory ballooning remain roadmap items. The [compatibility contract](docs/COMPATIBILITY.md) is the source of truth for shipped behavior.

## Quick start

Requirements: macOS 26+, Apple Silicon, Xcode with Swift 6.2 or newer, Docker CLI, and the signed [Apple Container 1.3.x release](https://github.com/apple/container/releases/tag/1.3.1). Docker Desktop is not required.

```sh
make build
container system start
./bin/dockair doctor
./bin/dockair start
eval "$(./bin/dockair env)"

docker version
docker run -d --name dockair-web --memory 256m --cpus 1 \
  -p 127.0.0.1:8080:80 python:3.12-alpine \
  sh -c 'mkdir -p /www; echo "Hello from DockAir" > /www/index.html; python3 -m http.server 80 --directory /www'
curl --retry 5 --retry-all-errors --retry-delay 1 http://127.0.0.1:8080
docker logs dockair-web
docker exec dockair-web uname -m
docker rm -f dockair-web

./bin/dockair stop
unset DOCKER_HOST
```

If `DOCKER_CONTEXT` is set, unset it before using `DOCKER_HOST`, or pass `docker --host unix:///your/socket/path ...` explicitly. DockAir does not replace Docker's global socket or change your current Docker context.

To keep Docker connected across terminals, create a context once and select it:

```sh
docker context create dockair --description "DockAir Swift gateway" \
  --docker "host=unix://$HOME/.dockair/docker.sock"
unset DOCKER_HOST DOCKER_CONTEXT
docker context use dockair
docker version
```

If the context already exists, skip its creation. For a custom data directory, use that directory's socket path. An error mentioning `/var/run/docker.sock` means Docker is still targeting its default endpoint; `docker context use dockair` selects the saved DockAir endpoint. The runtime and gateway must still be running. Return to the previous endpoint with `docker context use default`, or select another saved context.

Published ports need Local Network access for Apple's `container-runtime-linux` helper. If macOS requests it, allow access for that helper; its setting is under Privacy & Security → Local Network.

DockAir’s executable, gateway, runtime adapter and tests are Swift. SwiftNIO serves the Docker API; Apple’s `ContainerAPIClient` manages containers, images, networking and sandbox processes over XPC. Builds invoke Apple’s Swift `container build` command. Apple Container owns the microVMs. Stopping DockAir leaves running containers intact.

## Commands

| Command | Purpose |
| --- | --- |
| `dockair start` / `serve` | Background / foreground gateway |
| `dockair stop` / `status` | Stop the gateway / inspect readiness |
| `dockair env` | Print the shell export for this socket |
| `dockair doctor` | Check the host, runtime and Docker CLI |
| `dockair build [native flags] .` | Use all build features supported by the native CLI |
| `dockair sandbox [flags] script.py` | Execute Python in a disposable VM with networking disabled |

Use `--data-dir`, `--socket` and `--container-bin` with gateway commands. The environment equivalents are `DOCKAIR_HOME`, `DOCKAIR_SOCKET` and `DOCKAIR_CONTAINER`. Defaults are `~/.dockair`, `~/.dockair/docker.sock` and `container` from `PATH`. A custom socket needs a private parent directory and a path under 103 bytes on macOS. `dockair build` takes native build flags; select its runtime with `DOCKAIR_CONTAINER`.

`docker pull` displays live aggregate download bytes and completed-blob counts from Apple's image service. Docker renders a progress bar in a terminal; redirected output contains progress lines. Already cached images can finish quickly. Detached runs accept the terminal dimensions sent by Docker even when TTY allocation is disabled.

## Exit status

DockAir observes exits through Apple’s Swift process client and saves the result:

```sh
docker run -d --name exit-demo --network none alpine:3.22 sh -c 'sleep 1; exit 23'
docker wait exit-demo                  # prints 23
docker inspect -f '{{.State.ExitCode}}' exit-demo
docker rm exit-demo
```

A run whose exit was not observed (for example, one that finishes while DockAir is stopped) has an unknown exit code. DockAir reports this explicitly.

## Shared volumes

```sh
docker volume create shared
docker run -d --name writer --memory 256m --cpus 1 \
  -v shared:/data alpine:3.22 sleep 300
docker run -d --name reader --memory 256m --cpus 1 \
  -v shared:/data:ro alpine:3.22 sleep 300
docker exec writer sh -c 'echo shared-data > /data/proof.txt'
docker exec reader cat /data/proof.txt
docker rm -f writer reader
docker volume rm shared
```

Volumes live in `~/.dockair/volumes/NAME/_data`. They can be attached to multiple VMs; removal is refused while a managed container references them, including stopped containers. New volumes are empty: Docker's image-to-volume copy-up is not implemented. Host filesystem permissions, case sensitivity and database behavior need workload-specific validation.

## Builds and sandboxing

```sh
# Docker's classic build API, translated to Apple's BuildKit-backed builder:
DOCKER_BUILDKIT=0 docker build -t my-app:dev .

# Native build features such as secret/SSH forwarding:
./bin/dockair build --secret id=token,src=./token.txt -t my-app:dev .

# No network and a read-only mount containing only the submitted script:
./bin/dockair sandbox --timeout 10s --memory 512M --cpus 2 script.py
```

Sandbox timeout includes image preparation. Cancellation kills the guest process and cleanup explicitly deletes its VM; an outstanding native image-preparation request can delay completion until Apple’s service returns. Pre-pull the image with `container image pull python:3.12-alpine` for repeat runs. DockAir explicitly removes the named sandbox after completion, timeout or interruption using a separate cleanup task. No GPU or host AI endpoint is exposed by this profile.

For private registries, use `container registry login`. Forwarding Docker's saved credentials is not implemented; use an empty `DOCKER_CONFIG` for this client if it automatically supplies registry credentials.

## Development and verification

```sh
make check          # Swift formatting and tests
make build          # bin/dockair

# Real Docker CLI / Apple microVM tests (the Apple service must be running):
DOCKAIR_TEST_RUNTIME="$(command -v container)" \
  make test-native

# Also exercise a real Dockerfile build (starts Apple's builder VM):
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_BUILD=1 \
  make test-native
```

Default tests use a fixture runtime and exercise the real Docker CLI when installed. Full Xcode is needed for Swift Testing; `make` selects `/Applications/Xcode.app` when available without changing your global developer setting. Native tests create temporary containers and networks and clean them up; pulled Alpine and Python images remain cached. Tests need permission to bind local Unix sockets. See [verification results](docs/VERIFICATION.md) and [implementation architecture](docs/IMPLEMENTATION.md).

## Next milestones

1. Interactive attach/TTY and native event reconciliation after daemon restarts.
2. Network aliases and service DNS, restart/health supervision, and a certified Compose matrix.
3. BuildKit session proxying, archive transfer, Testcontainers and Dev Containers verification.
4. Optional host inference integration, filesystem notifications and measured VM resource management.

No claim of complete Docker compatibility, zero memory use, fixed boot latency or unbreakable sandboxing is made by this implementation.

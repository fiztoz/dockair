# Dev Containers on DockAir

DockAir 0.15 verifies an image-based workflow with **Dev Containers CLI 0.89.0**, **Node 26.2.0** and **Alpine 3.22**. This covers the CLI and the supplied configuration; VS Code attachment, arbitrary templates, Features, Dockerfile builds and Compose configurations are not certified.

## Verified workflow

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

The native harness also removes its own recorded containers when setup fails before returning an ID. It does not change the user's gateway, context or default builder.

## Repeat the verification

```sh
npm ci --prefix examples/devcontainers --ignore-scripts
container system start
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_DEVCONTAINERS=1 \
  make check FILTER=nativeDevContainersCLI
```

Normal `make check` skips this native test and does not require the Node package. The Docker CLI must be on `PATH`.

To use the example with your gateway:

```sh
./bin/dockair start
eval "$(./bin/dockair env)"
examples/devcontainers/node_modules/.bin/devcontainer up --workspace-folder examples/devcontainers
examples/devcontainers/node_modules/.bin/devcontainer exec --workspace-folder examples/devcontainers sh -c 'pwd; uname -m'
```

The `up` result includes the container ID for later `docker stop` or `docker rm --force --volumes`. The example's lifecycle commands append `.created-proof` and `.started-proof` in its workspace.

## Limits

`HostConfig.Mounts` accepts `Consistency: "cached"` for bind mounts as an advisory hint using Apple's ordinary VirtioFS behavior. It does not select a different cache implementation or promise a synchronization deadline. Explicit `consistent` / `delegated` modes, hints on named volumes and cache options in the short `-v` syntax remain unsupported. Host-to-guest file notification delivery is unverified; the test checks file contents through explicit reads.

Host-backed volumes do not provide full Linux ownership semantics. Do not infer support for arbitrary package installers, non-root workspace ownership changes or database data directories from this root-only example. Features and UID-update builds need their own verification. Buildx's separate remote-driver workflow is documented in [BUILDKIT.md](BUILDKIT.md); the default Docker-driver build path remains unsupported. Port forwarding by an editor, debugger attachment, GUI tooling and IDE extension installation were not exercised.

The workflow follows the [official CLI](https://github.com/devcontainers/cli/tree/v0.89.0) and its [image-based startup path](https://github.com/devcontainers/cli/blob/v0.89.0/src/spec-node/singleContainer.ts). DockAir's [compatibility contract](COMPATIBILITY.md) applies to every generated Docker request.

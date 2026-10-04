# Dev Containers on DockAir

DockAir 0.18 verifies image-based startup and Dockerfile builds with a local v2 Feature using **Dev Containers CLI 0.89.0**, **Node 26.2.0** and **Alpine 3.22**. With **VS Code 1.140.0 / Dev Containers 0.469.0**, one patched 2 GiB run passed all five file-delivery checkpoints, but a fresh longer replay reproduced pending saves and remote extension-host timeouts. The patched 512 MiB comparison passed initial/repeated saves and normal window reload, then stalled after gateway restart. IDE recovery and sustained responsiveness remain uncertified. The broader CLI scenario also exercises official registry templates and the public `common-utils` Feature with a digest lock. A separate 2 GiB Code session verifies editor HTTP forwarding. These results cover the selected configurations; arbitrary templates, Features and Compose-based Dev Containers remain unverified.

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

This verifies a local Feature with no external dependencies. The separate registry scenario below exercises one public Feature; arbitrary installers, dependency ordering and end-to-end UID rewriting remain uncertified. The CLI appends Feature stages to the Dockerfile, so this scenario does not require a separately loaded local base image.

## Registry templates and Features

The [registry scenario](../examples/devcontainers/verify-registry.mjs) downloads and renders the official `ghcr.io/devcontainers/templates/alpine:3.5.0` template with `imageVariant: "3.22"`, then adds `ghcr.io/devcontainers/features/common-utils:2` through `templates apply`. It retains the template's `mcr.microsoft.com/devcontainers/base:alpine3.22` image and adds bounded test settings: root, no UID update or environment probe, one CPU and 1 GiB memory. It checks registry Feature metadata, Bash/Git execution, workspace content and lifecycle behavior. The generated lock records the resolved OCI digest and integrity; frozen-lock reuse and restart must retain both the container ID and exact lock bytes.

A second case applies `ghcr.io/devcontainers/templates/docker-existing-dockerfile:1.3.2` and uses its generated `.devcontainer/Dockerfile` / `..` context unchanged. A supplied Alpine Dockerfile creates a proof file, and the same registry Feature installs Git. The script verifies the proof, tool and frozen-lock reuse. These two templates cover image and Dockerfile configurations; they do not certify every template or Feature installer. Feature options disable Zsh/Oh My Zsh, package upgrades and user creation.

The passing registry run used a populated builder cache. Initial native image pulling exceeded the 180-second client deadline, and two cold Docker-driver builds lost their streams while downloading the larger base-image layers (`connection is draining`). An independent native `container build` using the same public base completed and populated the builder cache; subsequent DockAir builds passed. Cold large-image download behavior remains unresolved. The harness does not automatically warm the builder or conceal a failed cold run. Pulled public images and builder cache remain; only test containers and tags matching the temporary workspace hash are removed.

## UID rewrite controls

The [UID scenario](../examples/devcontainers/verify-uid.mjs) builds the pinned CLI's actual `scripts/updateUID.Dockerfile` using the public Alpine Dev Container base. It checks the rewritten `vscode` UID/GID and home ownership in a real guest. If the requested host GID belongs to another existing group, the CLI script preserves the old GID; on this machine host UID/GID `503:20` becomes guest `503:1000`, because Alpine's `dialout` group already owns GID 20.

CLI 0.89.0 disables automatic UID updates on macOS. A temporary Node preloader changes only that test process's platform to Linux, exercising the CLI's UID branch with the actual host IDs. Its generated UID build uses the previously built local image and fails. The CLI wraps the build error without the underlying Docker stderr, so the script independently replays the UID build with modern Buildx: BuildKit tries to resolve the local-only tag from Docker Hub and rejects it. The scenario passes only if the public-image rewrite succeeds and both expected local-image controls fail at their specified stages. This is explicit blocker coverage, not a working end-to-end UID update or a native Linux-host certification. The preloader does not modify the installed CLI.

## VS Code staged editor verification

The manual [IDE helper](../examples/devcontainers/verify-ide.mjs) prepares a private gateway, an isolated VS Code profile and a Docker wrapper bound to that gateway. It uses the installed Dev Containers extension and copies the build configuration with **2 GiB RAM and one CPU** for the IDE. The copy sets `shutdownAction: "none"` so closing the test client cannot stop the guest and invalidate recovery verification. **Reopen in Container** reuses the CLI-created container and installs the matching Alpine arm64 VS Code server. The integrated guest terminal executes the Feature tool and architecture check; subsequent remote-editor saves pass independent exact-content checks on both host and guest.

The first corrected 2 GiB run passed all five file checkpoints and final verification, retaining its original container ID and native start time. A later replay showed why file delivery alone is insufficient: its settled challenge initially missed the host file, then reached disk while Code continued displaying a dirty marker and pending save. The 512 MiB replay also left its post-reconnect edit pending despite host-file delivery. Protocol 3 therefore adds explicit manual editor-ready observations; neither failing replay passed the stricter baseline or entered the optional soak. An independent raw exec replay proved output loss at the old 64-frame queue limit, and the fix waits for socket delivery instead of dropping burst output. It does not resolve every IDE symptom. The [run ledger](VERIFICATION.md) retains the failures and the earlier passing file-delivery replay.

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

`checkpoint` requires the operator's `--editor-ready` confirmation, compares exact host and guest file contents, verifies the workspace ownership label, the unchanged running guest and a `.vscode-server` process, then saves an ordered timestamped record including `editorReady: true`. The helper does not inspect the GUI itself. Failed proof checks clear any prior completion flag and record the failing stage; each verification Docker call has a 30-second deadline. `check` requires all five readiness records and the recorded gateway restart before repeating those checks. Earlier protocol-2 sessions contain file evidence but lack these readiness records; prepare a fresh run for protocol 3. The helper never writes `ide-proof.txt`; perform the saves in the remote editor. These are manual observations with independent content checks, not an unattended GUI test or proof of arbitrary-session reliability. `cleanup` selects containers by the exact temporary workspace label, removes that workspace's generated image tags and stops only its private gateway. The profile, logs and proof files remain in the printed temporary directory. The helper's disposable profile trusts the fixture authored by this repository; use it only for this check.

### Longer reconnect and save check

After the five stages and `check` pass, start an optional soak with `soak-next SESSION`. It issues one new random challenge at a time. Append it in the remote editor, retaining all earlier lines, and run `soak-save SESSION --editor-ready` after at least 60 seconds from the preceding soak checkpoint (or soak start), confirming that the editor finished saving. Repeat `soak-next` and `soak-save` for at least six fresh saves. Between completed saves, run `soak-restart SESSION`, reconnect using Code's reload prompt, then request the next challenge. Restart at least twice in different rounds.

`soak-check SESSION --editor-ready` requires the last fresh save to be at least ten minutes after soak start and at least 60 seconds after the final gateway restart; its challenge must have been issued after that restart. It repeats the exact-content and unchanged-guest checks and records `soak.verifiedAt`. A pending challenge, too few saves, insufficient elapsed time or missing recovery cannot pass. The same commands support the 512 MiB configuration. This is a bounded manual soak, not a claim of indefinite IDE reliability.

If Code retains a dirty marker, pending save or connection error, run `editor-failed SESSION` instead of confirming readiness. It records the operator's observation at the next stage and clears completion flags, including any soak result. Preserve the logs and proof, close the isolated client, then run normal cleanup. A disk-content success cannot override an unresolved client failure.

## Editor HTTP forwarding

Prepare a separate session with the optional forwarding fixture:

```sh
DOCKAIR_IDE_FORWARD=1 node examples/devcontainers/verify-ide.mjs prepare
```

It adds `forwardPorts: [8123]` and a port label only to the disposable configuration. After CLI startup it installs Alpine's `busybox-extras` and starts an HTTP service bound to **guest loopback** with a unique response. Launch Code with the printed isolated arguments and select **Reopen in Container**. Open Code's **Ports** view and observe the local address assigned to guest port 8123. For an observed `localhost:8123` tunnel:

```sh
node examples/devcontainers/verify-ide.mjs forward-check /private/tmp/dockair-ide-SESSION/session.json 8123 --editor-forwarded
```

The flag confirms the operator inspected the Ports row; the helper does not read the UI. It independently compares guest-loopback and host-localhost HTTP responses, verifies the unchanged guest and requires an empty Docker port-publication map. A passing result records `forwarding.verifiedAt` and the observed local port. A failed check clears that forwarding result. Close the isolated client and run normal `cleanup`. This verifies one editor tunnel; it does not establish tunnel recovery after gateway restart, debugger attachment or sustained editor-save responsiveness.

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

`HostConfig.Mounts` accepts `Consistency: "cached"` for bind mounts as an advisory hint using Apple's ordinary VirtioFS behavior. It does not select a different cache implementation or promise a synchronization deadline. Explicit `consistent` / `delegated` modes, hints on named volumes and cache options in the short `-v` syntax remain unsupported. Host-to-guest file notification delivery is unverified; the test checks file contents through explicit reads.

Host-backed workspace binds do not provide arbitrary Linux ownership changes. Both workspace examples run as root. Executing a Feature tool as the existing UID 1000 user does not certify non-root workspace writes or ownership changes. New anonymous and opt-in named [ext4 volumes](LINUX_VOLUMES.md) provide separate Linux storage semantics. The public-image UID rewrite control passes, but forced CLI UID updates and local-image `FROM` still need image-store integration. Buildx's Docker and remote driver workflows are documented in [BUILDKIT.md](BUILDKIT.md). A separate root IDE session verifies one loopback HTTP tunnel through Code's Ports view. Forwarding recovery, debugger attachment, shell environment probes, GUI tooling, remote IDE extension installation and non-root VS Code sessions remain unverified.

The workflow follows the [official CLI](https://github.com/devcontainers/cli/tree/v0.89.0), the [v2 Feature specification](https://github.com/devcontainers/spec/blob/main/docs/specs/devcontainer-features.md) and its [startup/build path](https://github.com/devcontainers/cli/blob/v0.89.0/src/spec-node/singleContainer.ts). DockAir's [compatibility contract](COMPATIBILITY.md) applies to every generated Docker request.

# Dev Containers on DockAir

DockAir 0.18 verifies image-based startup and Dockerfile builds with a local v2 Feature using **Dev Containers CLI 0.89.0**, **Node 26.2.0** and **Alpine 3.22**. With **VS Code 1.140.0 / Dev Containers 0.469.0**, one patched 2 GiB run passed all five file-delivery checkpoints, but a fresh longer replay reproduced pending saves and remote extension-host timeouts. The patched 512 MiB comparison passed initial/repeated saves and normal window reload, then stalled after gateway restart. IDE recovery and sustained responsiveness remain uncertified. These results cover the supplied configurations; arbitrary templates, registry Features and Compose-based Dev Containers remain unverified.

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

This verifies a local Feature with no external dependencies. It does not certify arbitrary installers, registry Feature downloads, dependency ordering or UID rewriting. The CLI appends Feature stages to the Dockerfile, so this scenario does not require a separately loaded local base image.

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

## Repeat the verification

```sh
npm ci --prefix examples/devcontainers --ignore-scripts
container system start
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_DEVCONTAINERS=1 \
  make check FILTER=nativeDevContainersCLI
```

For both CLI configurations, also start Apple's builder and enable build verification:

```sh
container builder start
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_DEVCONTAINERS=1 DOCKAIR_TEST_BUILD=1 \
  make check FILTER='nativeDevContainersCLI|nativeDevContainersBuild'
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

Host-backed workspace binds do not provide arbitrary Linux ownership changes. Both workspace examples run as root. Executing a Feature tool as the existing UID 1000 user does not certify non-root workspace writes or ownership changes. New anonymous and opt-in named [ext4 volumes](LINUX_VOLUMES.md) provide separate Linux storage semantics. Forced UID-update builds and local-image `FROM` need separate image-store integration. Buildx's Docker and remote driver workflows are documented in [BUILDKIT.md](BUILDKIT.md). Editor port forwarding, debugger attachment, shell environment probes, GUI tooling, remote IDE extension installation and non-root VS Code sessions were not exercised.

The workflow follows the [official CLI](https://github.com/devcontainers/cli/tree/v0.89.0), the [v2 Feature specification](https://github.com/devcontainers/spec/blob/main/docs/specs/devcontainer-features.md) and its [startup/build path](https://github.com/devcontainers/cli/blob/v0.89.0/src/spec-node/singleContainer.ts). DockAir's [compatibility contract](COMPATIBILITY.md) applies to every generated Docker request.

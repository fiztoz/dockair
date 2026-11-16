# Dev Containers on DockAir

DockAir 0.21 targets Apple Container 1.7.x. The results below were recorded on 0.19 with Apple Container 1.3.1 and the patched 0.42.0 guest; on 1.6.0 and 1.7.1 only the exec stream check and the native Dev Containers tests were re-run (see [Large duplex exec regression](#large-duplex-exec-regression)). On 2026-11-16, on the stock 1.7.1 guest with VS Code 1.146.0 / Dev Containers 0.473.0, the 15-minute API soak and the manual five-stage editor check (2 GiB, no timer flag) both passed again. The 0.19 verification covers image-based startup and Dockerfile builds with a local v2 Feature using **Dev Containers CLI 0.89.0**, **Node 26.2.0** and **Alpine 3.22**, plus a Compose-built Python/PostgreSQL CLI workspace. With **VS Code 1.140.0 / Dev Containers 0.469.0**, one patched 2 GiB run passed all five file-delivery checkpoints, but a fresh longer replay reproduced pending saves and remote extension-host timeouts. The patched 512 MiB comparison passed initial/repeated saves and normal window reload, then stalled after gateway restart. A later ordinary-launch 2 GiB replay passes all five editor-ready stages and a ten-minute/two-restart soak on the unchanged VM. The later investigation traced one failure to a guest I/O deadlock and separately reproduced covered-window timer delays. The patched guest plus timer flag passes a 15-minute API soak with 37 saves; a fresh 512 MiB API replay also passes 37 document rounds and two timed gateway outages using the new client helper. Repeated Code launches against an older 512 MiB guest still reproduce long delays, and all-day stability remains unverified. The broader CLI scenario also exercises official registry templates and the public `common-utils` Feature with a digest lock. A separate 2 GiB Code session verifies editor HTTP forwarding. These results cover the selected configurations; arbitrary templates, Features and Compose workspaces remain unverified.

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

This verifies a local Feature with no external dependencies. The separate registry scenario below exercises one public Feature, and the UID scenario exercises a derived local base. Arbitrary installers and dependency ordering remain unverified. The CLI appends Feature stages to the Dockerfile, so this scenario does not require a separately loaded local base image.

## Compose application workspace

The [Compose configuration](../examples/devcontainers/compose/.devcontainer/devcontainer.json) selects the `app` service and `/app` workspace from the [Python/PostgreSQL development example](../examples/compose-development/README.md), with root, no UID update or environment probe, and the normal application command. The [verifier](../examples/devcontainers/verify-compose.mjs) copies the application into its temporary workspace. `nativeDevContainersCompose` passed with CLI 0.89.0 and Compose 5.6.0.

| Operation | Evidence |
| --- | --- |
| Build and startup | CLI-generated Compose build and run overrides start the application and PostgreSQL |
| Guest application | HTTP on guest loopback returns the expected message after database initialization over service DNS |
| Workspace and environment | Exec uses `/app`, receives `remoteEnv` and writes a file visible on the host |
| Lifecycle | `postCreateCommand` runs once; `postStartCommand` runs again after stop/up |
| Reuse and restart | Repeated `up` and stop/up retain the app's container ID |
| Cleanup | The unique project, database volume and generated app image are removed |

Compose 5.6.0 uses Buildx Bake. With the CLI's ordinary host temporary directory, its generated Dockerfile is outside the build context and Bake rejects it before contacting DockAir. The verifier sets `TMPDIR` only for its child processes to `.devcontainer/generated` inside the temporary workspace. This retains Bake's ordinary filesystem entitlement checks without a wildcard grant. The fixture verifies this explicit configuration; ordinary host-temp paths and GUI attachment/recovery for the Compose workspace are not certified. See [Bake's filesystem entitlements](https://docs.docker.com/reference/cli/docker/buildx/bake/#allow-extra-privileged-entitlement---allow).

```sh
make test-native FILTER=nativeDevContainersCompose \
  DOCKAIR_TEST_BUILD=1 DOCKAIR_TEST_DEVCONTAINERS=1
```

## Registry templates and Features

The [registry scenario](../examples/devcontainers/verify-registry.mjs) downloads and renders the official `ghcr.io/devcontainers/templates/alpine:3.5.0` template with `imageVariant: "3.22"`, then adds `ghcr.io/devcontainers/features/common-utils:2` through `templates apply`. It retains the template's `mcr.microsoft.com/devcontainers/base:alpine3.22` image and adds bounded test settings: root, no UID update or environment probe, one CPU and 1 GiB memory. It checks registry Feature metadata, Bash/Git execution, workspace content and lifecycle behavior. The generated lock records the resolved OCI digest and integrity; frozen-lock reuse and restart must retain both the container ID and exact lock bytes.

A second case applies `ghcr.io/devcontainers/templates/docker-existing-dockerfile:1.3.2` and uses its generated `.devcontainer/Dockerfile` / `..` context unchanged. A supplied Alpine Dockerfile creates a proof file, and the same registry Feature installs Git. The script verifies the proof, tool and frozen-lock reuse. These two templates cover image and Dockerfile configurations; they do not certify every template or Feature installer. Feature options disable Zsh/Oh My Zsh, package upgrades and user creation.

The original registry run used a populated builder cache after cold download failures. Version 0.19 fixes premature HTTP/2 stream closure and permits bounded gRPC bandwidth-probe traffic. A fresh Docker-driver build from `mcr.microsoft.com/devcontainers/base:ubuntu-24.04` downloaded its 155.71 MB, 74.30 MB, 28.86 MB and 13.46 MB layers, then returned a proof through local output. The original Alpine registry fixture and additional cold images remain separate checks. The harness does not reset shared cache or automatically warm the builder to hide a failure.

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

The [generator](../scripts/make-docker-wrapper.mjs) prints the absolute `dev.containers.dockerPath` setting to add to your Code settings. Its default is `DOCKAIR_SOCKET`, then `DOCKAIR_HOME/docker.sock`, then `~/.dockair/docker.sock`. It pins Node/Docker paths and the chosen endpoint while preserving the ordinary Docker configuration. It only creates the wrapper; it does not change Code settings, start a gateway or select a global Docker context. The selected gateway still needs the patched guest configuration described below. Reload the remote window after setting the path.

The first corrected 2 GiB run passed all five file checkpoints and final verification, retaining its original container ID and native start time. A later replay showed why file delivery alone is insufficient: its settled challenge initially missed the host file, then reached disk while Code continued displaying a dirty marker and pending save. The 512 MiB replay also left its post-reconnect edit pending despite host-file delivery. Protocol 3 therefore adds explicit manual editor-ready observations; neither failing replay passed the stricter baseline or entered the optional soak. An independent raw exec replay proved output loss at the old 64-frame queue limit, and the fix waits for socket delivery instead of dropping burst output. It does not resolve every IDE symptom. The [run ledger](VERIFICATION.md) retains the failures and the earlier passing file-delivery replay.

A later default 2 GiB session passed protocol 3's baseline, then stalled on its sixth soak save. A separate isolated launch with `--disable-background-timer-throttling` passed all five baseline stages and six fresh editor-ready saves over **643.354 seconds**, including two additional gateway restarts without a VM restart. Window placement changed to recover desktop-tool input, and occlusion during that successful soak is unconfirmed. A same-profile ordinary launch without the flag also passes all five stages and six fresh editor-ready saves over **641.700 seconds**, with two additional gateway restarts. Those bounded passes do not eliminate the earlier intermittent failures.

A later automated API probe reproduced **36–37 second save/write delays with the ordinary window covered**, after earlier operations passed. The first timer-flag comparison passed 28 saves over 332 seconds; the covered replay passed **29 saves over 476.550 seconds**, with no five-second warnings. See the [verification ledger](VERIFICATION.md). To prepare an isolated timer comparison, use `DOCKAIR_IDE_TIMER_CONTROL=1 node examples/devcontainers/verify-ide.mjs prepare` and launch its printed arguments. This records the flag in the session; it changes no global Code setting and does not fix the separate native duplex-stream failure below. The flag must reach a newly started Code process; passing it to an already running ordinary instance is not sufficient evidence. Automated API checks do not replace manual editor-ready observations.

Gateway restart can also trigger Dev Containers' misleading `Container no longer exists` error when its inspection races with the temporarily missing Docker socket. Check the guest with `docker inspect` after DockAir is running, then reload/reopen the Dev Container connection. The observed guest survived with its original start time. Automatic recovery from that race is not verified.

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

`DOCKAIR_INIT_IMAGE` still selects any init image for **new guests**; it is not required with the stock 1.7.1 guest. The setting applies at gateway startup: stop and restart the gateway with it, and recreate existing guests to use a different image. Without it, DockAir uses the pinned default `ghcr.io/apple/containerization/vminit:0.54.0` (Apple's configured image if the runtime provides one). Restarting the native container services recovered the separate host `VMNET_FAILURE`/NO-CARRIER condition; the [verification ledger](VERIFICATION.md) retains the failed controls and recovery evidence. During a measured save/build test, avoid sleep, reloading the test window, or restarting the gateway/native services; ordinary resource contention can still slow work.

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

The first command requires an active probe past its initial two-minute phase. The final check waits for neither an unfinished probe nor operator input: run it after the probe's `completed` event. These are supported-API and native-identity checks; they do not create manual GUI observations or establish all-day stability, debugger behavior or arbitrary non-root/Compose IDE recovery.

The reconnect client bounds local inspection attempts as well as retry delays by one 30-second budget. A hung inspection is terminated without emitting incomplete JSON; cancellation forwards the caller's signal and escalates to killing a signal-resistant Docker client after 250 ms. The diagnostic `DOCKAIR_DOCKER_TIMEOUT_MS` override accepts an integer from 1 through 30000 to shorten inspection/socket-preflight waits; other values retain the default. It never imposes a runtime limit on an already launched exec or replays that command. Explicit host/context overrides (including attached `-H…`/`-c…` forms), remote endpoints, genuine API errors and mutations remain non-retried. JavaScript offline tests cover these boundaries and are included in `make check`/CI using Node.js 26 for both the built-in test runner and helper subprocesses. No npm packages or live containers are needed. All-day/long-run work is deferred until core compatibility matures; the existing fifteen-minute checks remain optional evidence, not the next development prerequisite.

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

Host-backed workspace binds do not provide arbitrary Linux ownership changes. Both workspace examples run as root. The separate UID scenario verifies non-root workspace writes with the rewritten host UID and the CLI's group-collision behavior; it does not establish arbitrary ownership changes. New anonymous and opt-in named [ext4 volumes](LINUX_VOLUMES.md) provide separate Linux storage semantics. Published-image and local-base UID rewrites pass, including the forced CLI Linux-host branch. Buildx's Docker and remote driver workflows are documented in [BUILDKIT.md](BUILDKIT.md). A separate root IDE session verifies one loopback HTTP tunnel through Code's Ports view. Forwarding recovery, debugger attachment, shell environment probes, GUI tooling, remote IDE extension installation and non-root VS Code sessions remain unverified.

The workflow follows the [official CLI](https://github.com/devcontainers/cli/tree/v0.89.0), the [v2 Feature specification](https://github.com/devcontainers/spec/blob/main/docs/specs/devcontainer-features.md) and its [startup/build path](https://github.com/devcontainers/cli/blob/v0.89.0/src/spec-node/singleContainer.ts). DockAir's [compatibility contract](COMPATIBILITY.md) applies to every generated Docker request.

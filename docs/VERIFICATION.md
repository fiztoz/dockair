# Swift verification record

## 0.18.0 task 2: registry templates, UID controls and editor forwarding (2026-10-04)

The broader Dev Containers checks use CLI **0.89.0**, Node **26.2.0**, Docker **29.8.2**, Buildx **0.37.2**, VS Code **1.140.0** and Dev Containers **0.469.0** on the existing Apple Container service. This work adds verification helpers and documentation; it does not change gateway runtime behavior. The preceding implementation and failed IDE recovery evidence were committed as `c464933` after strict formatting and **134 enabled tests** passed (**155 total, 21 native skips**, 0.589 seconds excluding compilation).

The [registry scenario](../examples/devcontainers/verify-registry.mjs) applies official Alpine **3.5.0** (`imageVariant: 3.22`) and existing-Dockerfile **1.3.2** OCI templates, adds the public `common-utils:2` Feature, and verifies generated configuration, executable tools, workspace/lifecycle behavior, digest locking, frozen reuse and restart. The Feature resolved to **2.7.0**, OCI digest/integrity `sha256:3f63bbee7418dc940d9e5e7ab93ef3049acfe4dba3085b17ee45fe307fdba4e5`. Root, no environment probe/automatic UID update, one CPU and 1 GiB are explicit test overrides. The existing-Dockerfile case keeps the generated `.devcontainer/Dockerfile` and parent context. The final two-template native run passed in **44.151 seconds** (44.152 seconds for the suite).

The [UID scenario](../examples/devcontainers/verify-uid.mjs) executes the pinned CLI's actual UID Dockerfile against a published base, then checks user IDs and `/home/vscode` ownership. Host `503:20` becomes guest `503:1000`: the script deliberately preserves GID 1000 because Alpine's existing `dialout` group owns requested GID 20. The test derives that expected behavior from the base's group table. CLI 0.89.0 skips UID rewriting on macOS; a disposable process-platform preloader forces its Linux-host branch without modifying the installed CLI. The generated CLI UID build fails with a local-only base. Because the CLI wraps away the underlying Docker stderr, a separate modern Buildx replay verifies the precise local-image limit: it tries Docker Hub's `library/vsc-dockair-workspace-...:latest` and returns `failed to resolve source metadata` / `pull access denied` / `insufficient_scope`. The final control passed in **25.387 seconds**. It certifies the positive rewrite mechanism and the observed blocker, not end-to-end CLI UID updates or a real Linux-host workflow.

The experiment ledger retains failed setup/assertion attempts as well as the successful controls:

| Experiment | Outcome and implication |
| --- | --- |
| Initial Alpine registry startup | Failed after **332.504 s** overall; the 180-second Node client deadline interrupted base-image preparation. Apple's public base image was subsequently present. This was not proof of an invalid template tag. |
| UID public-base build before builder cache preparation | Failed after **14.505 s** with gRPC `the connection is draining` while downloading large layers. UID rewriting had not started. |
| Registry retry with Apple's image cache populated | Failed after **22.687 s** with the same stream closure during builder layer downloads. Apple's image store and BuildKit's cache are separate. |
| Independent native `container build` control | `FROM mcr.microsoft.com/devcontainers/base:alpine3.22` completed through Apple's native image resolver and transferred the **197.59 MB / 55.57 MB** layers into the builder. Export completed in **2.3 s**; the task-owned tag was removed afterward. |
| Registry case after native cache preparation | Alpine template, registry Feature, digest lock and restart passed in **25.478 s**. This demonstrates the warm-cache path; cold large-image builds remain unresolved. |
| First warm UID assertion | Build/run succeeded, but the test failed after **22.190 s** because it expected GID 20 rather than the CLI script's preserved GID 1000. The assertion now accounts for existing-group collisions. |
| UID CLI error assertions | **24.891 s** and **20.252 s** runs reached the generated UID build but could not match assumed underlying stderr in the CLI's wrapped error. The final harness separates CLI-stage evidence from a direct modern Buildx replay. |
| Second-template fixture assertion | Failed after **22.494 s** after the Alpine case passed: the test assumed `../Dockerfile`, while the downloaded template specifies `Dockerfile` relative to `.devcontainer`. The fixture was corrected to the generated path. |
| Final UID control | **25.387 s**, published rewrite/home ownership passed; forced CLI UID build and direct local-image Buildx control failed as expected. |
| Final two-template registry run | **44.151 s**, both downloaded configurations built and ran with the registry Feature; frozen-lock reuse passed. |

No new root cause or transport fix is claimed for the cold build-stream failures. Builder status and memory remained healthy when sampled (about **2,037,392 KiB MemAvailable**), and the same template/Feature passed after the independent cache control. The checks do not reset, stop or reconfigure the shared builder and do not automatically warm it to hide a failed cold run.

The forwarding fixture first failed because ordinary Alpine BusyBox lacks `httpd` (`/private/tmp/dockair-ide-3QRPMs`); its guest/tag/private gateway were removed. The corrected optional fixture installs Alpine's `busybox-extras` only in the disposable guest. In `/private/tmp/dockair-ide-BsJrBJ`, Code's Ports view showed **guest localhost:8123 → local localhost:8123**, label **DockAir forwarding proof**, running `httpd` PID 47 and origin **Dev Containers**. At **21:36:20.388 Asia/Bangkok**, `forward-check ... 8123 --editor-forwarded` independently matched the unique HTTP body on guest loopback and host localhost. Docker inspection had **no published ports**, and the same container `a0ec4796471cf65b3f9d69ed79d0ab26923a0142eba3a37689467b61d1e226f0` retained its original **21:32:50.903 Asia/Bangkok** native start time. `forwarding.verifiedAt` is retained in the session manifest. This was a separate forwarding check; it did not pass or override the stricter save/reconnect baseline from task 1.

The isolated Code client, guest, build tag and private gateway were removed; ordinary Code's Default profile was restored and showed Welcome. The profile/logs/forwarding manifest remain under the temporary session directory. Native harnesses remove partial-startup guests and only image repositories matching their unique workspace hash, including `-features`/`-uid` suffixes. Public base images and shared build cache remain. Final `make check SWIFTNIO_STRICT=1` passed strict formatting and **134 enabled tests** (**157 total, 23 native skips**) in **0.558 seconds**, excluding compilation. Syntax checks passed for all three new/extended JavaScript helpers, `git diff --check` passed, and **100 local Markdown link targets** were checked. Final native inventory contained only the pre-existing running builder with its original start time, and no task-owned image tags remained. The next work is local-image/build API integration and cold build-stream diagnosis, alongside the still-unresolved IDE save/reconnect failure.

## 0.18.0 follow-up: longer IDE replay and save readiness (2026-10-04)

The longer patched replay at **2 GiB / one CPU** (`/private/tmp/dockair-ide-3RntFJ`) reproduced a pending-save failure. Terminal execution and the initial, repeat, isolated-client restart and immediate gateway-reconnect file checkpoints passed on the original native run. The fresh settled challenge initially failed its exact host-content check at **20:32:36 Bangkok time**; Code displayed a dirty marker and `Saving 'ide-proof.txt': Writing into file...`. The challenge eventually reached disk while that client status remained pending. The status later cleared before the test client was closed. This is delayed and intermittent recovery, not evidence of stable save responsiveness.

Renderer logs recorded repeated remote extension-host unresponsiveness and `Aborted onWillSaveTextDocument-event after 1750ms`, both before and after gateway restart. During the later failure, direct gateway exec remained responsive and `/proc/meminfo` reported **1,513,636 KiB MemAvailable**. Guest process inspection showed old and new VS Code server trees alive. A debugger attempt initially targeted the pre-restart gateway PID and failed because that process had exited; attachment to the current private gateway then stalled and was cancelled. No usable debugger stack or validated new root cause was obtained, and no speculative runtime change was made. The guest, generated image and private gateway were removed; proof, manifest and logs remain.

This exposes a limitation in the earlier protocol-2 five-stage result: exact disk contents prove delivery but cannot establish that Code completed its save operation. Protocol 3 now requires an explicit manual `--editor-ready` observation for every checkpoint and soak save, records `editorReady: true`, and rejects older records without it at final verification. The helper does not inspect the GUI itself. Omitting that confirmation was exercised against the pending-save run and correctly rejected. Its completion flag remains unset; the earlier passing run is retained below as historical file-delivery evidence.

The helper also implements an optional bounded soak: at least ten minutes, six spaced fresh editor challenges, two additional private-gateway restarts, and a final challenge issued after the last restart with at least 60 seconds to settle. The 2 GiB replay failed the settled baseline, so it did not enter or pass that soak. JavaScript syntax and whitespace checks passed after the helper changes.

The patched **512 MiB / one CPU** comparison (`/private/tmp/dockair-ide-G8nYLD`) retained its original native start **20:15:55.317 Bangkok time**. With manual editor-ready observations, initial, repeat and normal **Developer: Reload Window** saves passed at **20:41:05.978**, **20:42:46.201** and **20:44:41.915**. The private gateway restarted at **20:44:47.122**. The reconnect challenge reached the host file, but Code kept a dirty marker, `Writing into file...` and a reconnecting status. Renderer keepalive logs reported **128 unacknowledged messages** and about **60 seconds** without received data. `editor-failed` recorded the reconnect failure at **20:48:18.441**, with no verification flag; no settled checkpoint or soak passed.

A gateway exec control initially returned exit 0 without the expected output, so it did not establish responsiveness or provide a memory sample. A subsequent bounded comparison of gateway exec and direct Apple `container exec` both produced no output and hit their **15-second** deadlines (**15,006 / 15,008 ms**), retained in `responsiveness.json`. This repeats the earlier low-memory native-exec delay while bypassing DockAir; it is insufficient evidence for a Docker-only cause and does not prove permanent deadlock or OOM. The transport fix still addresses its independently validated burst-output loss; neither IDE failure establishes a new runtime root cause.

Both test clients were closed and ordinary helper cleanup removed both guests, generated image tags and private gateways. The ordinary Code instance was reopened in its Default profile. The cancelled debugger and its leftover debugserver child were stopped. The final native inventory contains only the pre-existing BuildKit builder; evidence remains in both session directories. JavaScript syntax, all **95** local documentation targets and `git diff --check` passed. Swift runtime source was unchanged during this follow-up; the earlier automated/native transport checks remain separate evidence. Next work is to isolate the residual client/transport/server failure before claiming a passing soak or low-memory recovery.

## 0.18.0 follow-up: exec transport investigation (2026-10-04)

| Hypothesis | Disproof / distinguishing check |
| --- | --- |
| Exec output loses bytes under a burst or temporary client pause | Replay exact framed bytes without VS Code or a native VM, then compare fast and paused readers |
| Gateway restart leaves old server children that conflict with the new server | Check child lifetime separately; a failure without restart rules out orphaned servers as a necessary cause |
| VS Code or its remote extension host independently stalls | A failing raw exec transport replay rules out a VS Code-only explanation for that failure; the IDE still needs separate confirmation |
| Guest memory pressure alone causes the symptom | Earlier 2 GiB native exec and available-memory checks already contradict a memory-only fix |

The new `execOutputSurvivesPausedReader` replay emits 8 MiB as 4 KiB stdout chunks through the real Unix-socket HTTP upgrade and Docker stream framing. A paused receiver failed in **0.373s**, receiving only **266,240 bytes**, then failed again in **0.350s** with the same byte count. This matches 65 frames: the output path uses a 64-frame dropping `AsyncThrowingStream`, and the producer does not wait for delivery. No VS Code process, restart or native VM is involved. Fast and paused reader controls both then failed in **0.368s**, again receiving 266,240 bytes; a deliberate pause and orphaned server processes are not necessary triggers. The old 4 MiB echo control does not disprove this: its producer waits for incoming stdin and pipe reads, rather than emitting a burst independently of client reads.

LLDB then stopped in the actual output callback at the overflow branch. Its continuation storage showed `bufferingOldest(64)` and the terminal `503: exec client did not consume output fast enough`; the backtrace led directly to the fixture's burst loop. This confirms the transport failure mechanism, independently of the outstanding IDE symptom.

The working-tree fix adds `ExecOutput`, a one-frame handoff that serializes stdout/stderr producers and waits for acknowledgement after the awaited socket write. Client disconnect and cancellation release a pending producer; a detached TTY keeps draining discarded output. A startup error finishes the startup notification before waiting for diagnostic delivery, avoiding a circular wait before the socket consumer starts. The regression now covers fast/paused readers and pre-start failure (four cases), exact framed bytes, exit status, closed clients and cancelled writes.

Strict formatting and all **134 enabled local tests** passed (**155** total, **21** skipped native tests), with the final test run completing in **0.604s**, excluding compilation. The native `nativeInteractiveDockerCLI` scenario passed in **10.205s**, including an 8 MiB guest burst with the receiver paused, a detached exec draining 1 MiB and writing its guest completion marker, binary stdin/EOF, resize and terminal controls. The first detach assertion expected exit 0, while Docker **29.8.2** returned 1 for a local escape; the corrected control accepts either escape code and requires guest completion. An embedded Python comment syntax error was corrected before the passing replay. `make build` refreshed the 0.18.0 executable in **75.87s**. IDE confirmation follows separately; these results alone do not establish the cause of every editor save stall.

The first patched IDE replay (`/private/tmp/dockair-ide-jhbVEw`) passed initial and idle/repeated editor saves. UI command execution was unreliable, so the reload control used a full isolated-client quit/relaunch. A fresh editor save reached both files, but the verifier rejected the guest start timestamp changing from **10:53:03.188Z** to **11:43:07.120Z**: the copied Dev Containers configuration inherited the default stop-on-client-exit behavior. This is an invalid recovery control, not evidence of lost exec bytes. The helper now sets `shutdownAction: "none"` only in its disposable IDE copy, and records full client restart as an alternative `reloadMethod`. The failed guest/image/private gateway were removed; its logs and proof remain. A new session uses fresh challenges rather than resetting the failed timestamp/checkpoints.

The fresh patched replay (`/private/tmp/dockair-ide-cfjnda`) used **VS Code 1.140.0 / Dev Containers 0.469.0**, **2 GiB / one CPU**, the Dockerfile/local Feature fixture and an isolated profile/private gateway. The integrated guest terminal produced `feature-option-ok|aarch64|ide-terminal-ok`; all five independent editor challenges reached both host and guest. The original native start remained **11:50:59.133Z** throughout.

| Checkpoint | October 4 UTC | Observation |
| --- | --- | --- |
| Initial | 12:02:57.623Z | Terminal proof and first remote-editor challenge |
| Repeat | 12:12:07.064Z | Fresh editor challenge after idle time |
| Reload | 12:37:47.452Z | Full isolated-client quit/relaunch; `shutdownAction: "none"`; unchanged guest |
| Gateway restart | 12:37:59.711Z | Only the private gateway restarted |
| Reconnect | 12:38:51.745Z | Code's **Reload Window** reconnect prompt, then a fresh editor save |
| Settled | 12:40:28.828Z | New editor challenge over 60 seconds after reconnect |
| Final verification | 12:40:47.006Z | All five records, exact host/guest content, guest server and original start time; `verified: true` |

This passes the supplied five-stage IDE workflow after the transport fix. It does not prove that every earlier IDE symptom had this cause, certify a longer soak, or resolve the earlier 512 MiB native-exec delay. The test client was closed, its guest/image/private gateway removed, and the ordinary Code instance reopened in its Default profile. The final native inventory contains only the pre-existing BuildKit builder. Session proof/logs and the auxiliary `DockAir-Verification-jhbVEw` profile remain for inspection. JavaScript syntax, all **95** local documentation targets and `git diff --check` passed. Broader Dev Containers scenarios, IDE soak/low-memory recovery and Buildx image-store integration remain next work.

## 0.18.0 follow-up: staged IDE saves (2026-10-04)

The manual IDE helper now issues separate random challenges for initial save, a repeated save after at least 60 seconds, window reload, and private-gateway restart/reconnection, and a fresh settled save at least 60 seconds after reconnect. Each checkpoint compares the exact host and guest file, confirms the workspace label and original native start timestamp, and checks for the guest VS Code server. Completion requires all five stages; attachment or a pending editor save cannot pass. Session records retain checkpoint times and failed content/guest checks. The helper does not write the proof file.

A fresh **0.18.0** gateway run with the existing **VS Code 1.140.0 / Dev Containers 0.469.0** installed pair passed terminal execution and a real remote-editor save (`/private/tmp/dockair-ide-nlUj5n`). A second fresh run at **512 MiB / one CPU** (`/private/tmp/dockair-ide-qYac7b`) passed initial, repeat and reload checkpoints at **22:42:24Z**, **23:21:32Z** and **23:27:17Z** on October 3 UTC (October 4 Bangkok). The original native guest start was **22:29:10.684Z** throughout. The private gateway restarted at **23:27:40.800Z**; VS Code requested a window reload and its subsequent editor save stayed pending. The host proof did not receive the final challenge, so the reconnect checkpoint failed.

| Differential / evidence | Result and limit |
| --- | --- |
| Ordinary window reload before gateway restart | Remote editor save and independent host/guest checks passed |
| Private gateway restart, then IDE reload | Pending file save, unresponsive pty host, management/extension-host keepalive timeouts |
| Docker exec after failure | No output during the observation interval; later collected with exit 0, so this was a delay rather than a proven permanent deadlock |
| Direct Apple container exec | Also delayed while bypassing the Docker gateway, then eventually returned exit 0; a Docker-only explanation is insufficient for that interval |
| Native resource query | Timed out after a 15-second client deadline |
| Native guest log | `vminitd` reported its 80 MiB memory-high threshold both at initial boot and after restart; this is its own cgroup, not evidence of a VM OOM kill |
| Runtime source and stack sample | Host NIO loops remained in event waits; upstream graceful stop awaits guest kill/wait calls before VM shutdown, so an unresponsive guest can also prevent ordinary removal |
| Failed-run cleanup | Ordinary removal timed out after 180 seconds. Terminating only the owned native runtime allowed the helper to remove the guest/image and stop its private gateway. The builder was preserved |

Failed-run profile, proof, native stack sample and host extension logs remain in `/private/tmp/dockair-ide-qYac7b`. The 2 GiB / one-CPU comparison (`/private/tmp/dockair-ide-NXHRIm`) kept the same native start **00:41:54.811Z** on October 4 UTC. Initial, repeat, reload and immediate reconnect saves passed at **00:45:33.908Z**, **00:51:28.371Z**, **00:52:34.784Z** and **00:55:40.432Z**. The original four-stage final check also passed at **01:01:17.666Z**. A later edit stayed pending; a subsequent fresh settled challenge failed its exact host-content check. The helper was strengthened to require this fifth stage, and the same session was extended with its new challenge; its four-stage result is retained separately and its completion flag is cleared.

Native exec remained responsive during the later 2 GiB failure, with **1,508,264 KiB MemAvailable**. Guest VS Code logs contained `Unexpected SIGPIPE` on an old management connection and a workspace-lock `EEXIST` after restart; process inspection showed both old and new server trees alive. Source tracing confirms that upstream `ManagedProcess.kill` signals a single PID, so children can survive a cancelled shell exec. That is a concrete cleanup hypothesis, not proof that orphaned servers caused the later save stall. The host renderer recorded remote-extension-host unresponsiveness. A memory-only explanation is insufficient; no speculative runtime fix was made.

The five-stage verifier correctly rejected the missing settled challenge and recorded `lastFailure.stage = settled` with no `verified` flag. JavaScript syntax, invalid-memory rejection before allocation, all **95** local documentation targets, and `git diff --check` passed. The comparison guest/image/private gateway were removed with ordinary helper cleanup; profiles, logs and proof files remain. That run's final native inventory contained only the pre-existing BuildKit builder. Full IDE restart resilience was uncertified at this point; the subsequent transport investigation and patched five-stage replay are recorded above.

## 0.18.0: Dev Containers Dockerfiles, local Features and IDE probe (2026-10-03–04)

`make check SWIFTNIO_STRICT=1` passed strict formatting and all **131 enabled local tests** (**152** total including **21** skipped opt-in native tests). The final native pair, `nativeDevContainersCLI|nativeDevContainersBuild`, passed in **10.143s** against the 0.18.0 source. The build scenario uses CLI **0.89.0**, Node **26.2.0**, Alpine **3.22**, Apple's native BuildKit and an isolated Docker configuration.

The new scenario verifies multi-stage Dockerfile context/COPY, target and build argument; a local v2 Feature's installer/options/tool/environment/metadata; Feature and configuration lifecycle commands; an existing UID 1000 user's tool execution; workspace reads; reuse and restart; and generated image cleanup. No gateway build change was required. Registry Features, forced UID-update builds, local base images and arbitrary templates remain unverified.

The manual IDE probe used the then-current **0.17.0** release gateway, **VS Code 1.140.0** (`07f806f999227108933c2e30515b26eecc1fda74`) and **Dev Containers 0.469.0** in a private profile. **Reopen in Container** reused the CLI-created guest and installed its Alpine arm64 server. A real integrated workspace terminal executed the Feature tool and `uname -m`; its host-visible proof was exactly `feature-option-ok|aarch64|ide-terminal-ok\n`. The remote editor opened the proof file. Its later save remained pending, so **sustained IDE/editor operation is not certified**. The helper's final `check` requires a separately saved `ide-editor-ok` line to avoid treating attachment alone as full IDE success.

| Experiment | Result and implication |
| --- | --- |
| First native CLI/build pair | Image-based CLI passed in 4.893s; build scenario failed in 12.259s on a Feature environment assertion against merged configuration |
| Diagnostic build replay, 4.543s | Image configuration, guest environment and Feature lifecycle metadata were present; only merged `containerEnv` omitted the baked Feature ENV |
| Corrected build replay, 6.944s | Assertions against image ENV plus guest exec passed; diagnostics removed |
| Pair after cleanup-harness changes, 9.185s | Image-based and build/local Feature scenarios passed, including restart and cleanup |
| Initial IDE terminal check | Server process and exact host-visible guest terminal output passed |
| Remote editor save | Save stayed pending; host proof retained only its terminal line; extension logged initial forwarding reconnects and `Unexpected SIGPIPE` |
| 4 MiB exec echo | All 4,194,304 bytes preserved with exit 0; a general bulk stdin/stdout failure was not reproduced |
| Guest memory/kernel check | Guest had available memory; no OOM kill appeared in its kernel log |
| IDE reopen/control refresh | Accessibility content and screenshot disagreed; some controls reported no window/invalid element. No reliable save-failure differential or gateway root cause established |
| First cleanup | Container and image removed, then duplicate bare/latest references caused a missing-image error before gateway stop |
| Corrected cleanup | Removes only unique currently listed workspace-hash tags; retry stopped the private gateway successfully |
| Full local check | A version edit initially removed `dockerAPIVersion`; restoring the constant yielded a passing full check |
| Final 0.18.0 native pair, 10.143s | Both scenarios passed; final native inventory contained only the pre-existing BuildKit builder |

`make build` succeeded in **72.46s**, refreshed `bin/dockair`, and `--version` reports **0.18.0**. The private IDE container, generated image tags and gateway were removed. IDE profile/log/proof artifacts were retained under `/private/tmp/dockair-ide-iaWm4w` for investigation. Pulled base images and BuildKit cache remain. The pre-existing builder was started for these checks; the user's ordinary gateway/context was not changed.

This initial probe led to the staged IDE follow-up recorded above; the post-reconnect stability fix and broader Buildx image-store integration remain queued. See [DEVCONTAINERS.md](DEVCONTAINERS.md) for the exact matrix and repeatable CLI/manual workflows.

## 0.17.0: Linux volume ownership (2026-10-03)

`make check SWIFTNIO_STRICT=1` passed strict formatting and all **131 enabled tests** in **0.385s**, excluding compilation. Swift Testing reported 151 tests including twenty skipped native suites. Four new contract tests cover option/size validation before allocation, real ext4 superblock/private-file creation, persisted filesystem markers and legacy schema-1 decoding, exclusive references including duplicate destinations, rollback after failed mount resolution, replaced backing rejection and concurrent container creation. The legacy shared-anonymous-volume cleanup control explicitly retains host backing.

`make check FILTER='nativeDockerLinuxVolumes|nativeTestcontainersModules|nativeDockerAutomaticRemoval|nativeDockerCLI' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_TESTCONTAINERS=1 SWIFTNIO_STRICT=1` passed all **four native suites** in **34.350s**, excluding compilation. The new volume suite checks an empty ext4 mount, numeric `chown`/`chmod`, reading as the new owner, gateway restart while its VM stays alive, rejection of another reference while stopped, persistence after container replacement, read-only access and complete removal. The final volume test also asserts exact persisted content on the replacement VM.

The pinned PostgreSQL/Redis modules **12.1.0** now pass using their unmodified data locations on `postgres:17.6-alpine` and `redis:7.4.5-alpine`. PostgreSQL SQL create/insert/select and module snapshot/restore, plus Redis authenticated PING/SET/GET/DEL passed with Ryuk enabled. The earlier `PGDATA` and working-directory overrides were removed. Automatic anonymous-disk cleanup passed, and the existing Docker CLI test retained simultaneous writable/read-only sharing through an ordinary named host-directory volume. After adding the exact-content assertion and version bump, `nativeDockerLinuxVolumes` passed again in **6.382s**. Unrelated BuildKit, DNS, Dev Containers, sandbox and archive native suites were not rerun.

The implementation uses DockAir-owned sparse block files, not Apple's native volume registry. New anonymous mounts use journaled ext4; named mounts opt in with `type=ext4`. Existing volumes keep their backing. Disk sizes are validated before allocation, and files are synced before metadata publication. The formatter's `lost+found` is removed before the initial mount so database initialization receives an empty directory. A fixture compile error caused by throwing requests inside `async let` was corrected by constructing requests before dispatch. No database entrypoint or readiness workaround was needed in the native run. See [volume limits](LINUX_VOLUMES.md), [the database matrix](TESTCONTAINERS.md) and [the compatibility contract](COMPATIBILITY.md).

`make build` succeeded in **112.24s**, refreshed `bin/dockair`, and the executable reports **0.17.0**. All **87** local documentation links and `git diff --check` pass. The Apple Container service was stopped at the first native inventory attempt and was started for verification. The final native inventory contains only the pre-existing stopped BuildKit builder; no test workloads remain. Pulled images remain cached. No existing DockAir gateway was restarted.

The next roadmap task is broader Dev Containers builds, Features and IDE verification. Concurrent sharing of Linux-owned storage, migration of existing host-backed data, volume copy-up and resizing remain outside this release.

## 0.16.0: Buildx Docker-driver image loading (2026-09-14)

`make check SWIFTNIO_STRICT=1` passed strict formatting and all **127 enabled tests** in **0.346s**, excluding compilation. Swift Testing reported 146 tests including nineteen skipped native suites. Eight new contract tests cover fragmented/coalesced gRPC messages, malformed protobuf and message limits, modern/legacy exporter translation with unknown-field preservation, unsupported options and concurrent session registration, worker capability adaptation, imported image IDs, connection capacity/duplicate-session release, upgrade validation before native work, stale/duplicate import completion, import acknowledgement/failure, and cancellation/disconnect drainage. Parameterized importer controls hold the native read pending and verify staging remains until completion.

`make check FILTER='nativeBuildKitSessions|nativeDockerCLI|nativeInteractiveDockerCLI' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_BUILD=1 SWIFTNIO_STRICT=1` passed all **three native suites** in **25.080s**, excluding compilation, using Docker CLI **29.8.0**, Buildx **0.37.1** and Apple Container **1.3.1**. The Docker-driver checks run through an isolated Docker configuration and gateway: inspect the default builder, build a fresh tagged image with `COPY` and a required secret mount, load it automatically, inspect the ID written by `--iidfile`, run it and verify exact content, use `DOCKER_BUILDKIT=1 docker build --load`, and verify exact local-export content. Existing remote local/OCI exports, HTTP image loading, explicit `--load` and `default-load=true` also pass. Docker CLI lifecycle, shared volumes, ports, classic builds and image operations, plus interactive stdin/EOF, PTYs, resize and detach/reattach pass alongside them. Unrelated Testcontainers, Dev Containers, DNS, sandbox and stopped-archive native suites were not rerun.

The integration ledger exposed two contract mismatches:

| Reproduction | Evidence and correction |
| --- | --- |
| Default Docker-driver build rejected `prefer-image-digest`. | Buildx interprets the native worker's snapshotter label as Docker-engine containerd-store support. Filtering that label on the Docker endpoint prevents unsupported capability selection and default attestations; the separate remote endpoint remains transparent. The full Docker-driver context/secret and default/explicit image-load scenario then passed. |
| `--iidfile` output could not be inspected, first with the config digest and then the exporter manifest digest. | Buildx prefers `containerimage.config.digest`, while Apple's importer can wrap the exported manifest in a new index. The adapter now reads back the imported native descriptor before acknowledging the file transfer, returns that descriptor/ID in SolveResponse, and omits the classic config-ID alias. Native inspection of the exact iidfile value passes. |

Image imports share the existing 512 MiB encoded/expanded/repacked bounds, tar validation and five-minute repack/import deadlines. A native failure cannot become a successful build, and stale completion tokens cannot publish into a reused session. Native calls that ignore cancellation still delay cleanup; imported tags are not rolled back on disconnect. The adapter does not synchronize Apple's stored images back into BuildKit for `FROM`, implement legacy builder-v2 REST builds, or advertise engine containerd-store features. See the [BuildKit matrix](BUILDKIT.md) and [compatibility contract](COMPATIBILITY.md).

`make build` succeeded in **31.00s**, refreshed `bin/dockair`, and the executable reports **0.16.0**. The final native inventory contains only Apple's BuildKit builder; no test workloads remain. Strict formatting, local documentation links and `git diff --check` pass. Pulled images and builder cache remain. The existing user gateway was not restarted; restart it to load the new binary.

The next roadmap task is Linux volume ownership semantics for default database images, followed by broader Dev Containers verification.

## 0.15.0: database modules and Dev Containers (2026-09-14)

`make check SWIFTNIO_STRICT=1` passed strict formatting and all **119 enabled tests** in **0.329s**, excluding compilation. Swift Testing reported 138 tests including nineteen skipped native suites. Two new local tests cover cached read-only/read-write workspace binds, retained source/access/configuration, and rejection of unsupported consistency values/types before native resource creation.

`make check FILTER='nativeTestcontainersModules|nativeDevContainersCLI|nativeTestcontainersNode|nativeTestcontainersRyuk|nativeInteractiveDockerCLI' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_TESTCONTAINERS=1 DOCKAIR_TEST_DEVCONTAINERS=1 SWIFTNIO_STRICT=1` passed all **five native suites** in **20.131s**, excluding compilation. The new database and Dev Containers suites passed alongside existing pre-start injection, explicit/concurrent automatic TCP/UDP, HTTP readiness, UDP echo, exec and explicit-cleanup checks; Ryuk normal-exit/SIGKILL cleanup and interactive Docker stdin/EOF, terminal resize, detach/reattach and exec also passed. Unrelated native BuildKit, DNS, Compose, sandbox and archive suites were not rerun.

The pinned client versions are **Testcontainers 12.1.0**, its PostgreSQL/Redis modules **12.1.0**, **pg 8.23.0**, **redis 6.2.1**, **Dev Containers CLI 0.89.0**, and **Node 26.2.0**. The database images are `postgres:17.6-alpine` and `redis:7.4.5-alpine`; the Dev Containers image is `alpine:3.22`. Dependencies are test-only, installed with lifecycle scripts disabled and locked in their example directories. Sandboxed npm queries failed DNS resolution; the authorized network retry and installs succeeded.

The reproduction ledger separates gateway behavior from client/test configuration:

| Run | Observation and consequence |
| --- | --- |
| Initial native pair, 15.732s | Dev Containers failed in 1.213s because the default workspace bind sends `Consistency: cached`. Database startup returned HTTP 409 from a readiness exec after the process exited. |
| Explicit workspace bind without a cache hint; Testcontainers debug logging, 5.144s | Dev Containers completed its real operations but exposed a test assertion error: `postStartCommand` runs twice across initial start/reuse/restart, not three times. Database guest logs showed `chmod`/`chown: Operation not permitted` at PostgreSQL's default data directory and Redis's working directory. Both failures precede readiness, ruling out a host-port or health-check translation fix. |
| Guest-local database paths and corrected lifecycle assertion, 7.621s | Both suites passed. PostgreSQL keeps data at `/var/lib/postgresql/dockair-data`; Redis uses `/tmp`. Default module readiness is retained. SQL create/insert/select, snapshot/restore, authenticated Redis PING/SET/GET/DEL, and all Dev Containers workspace/exec/restart checks passed. |
| Default cached workspace bind restored after validation change, debug logging removed, 7.222s | Both native suites passed again. Local bind tests exposed a fixture assertion comparing `/private/tmp` with Foundation's canonical `/tmp` spelling; the assertion now compares resolved paths. |
| Full local suite | All 119 enabled tests passed after that assertion correction and the version update. |

Swift formatting issues in the initial test additions were corrected before their respective test runs. The failed requests cross Node, Docker CLI/HTTP and native XPC process boundaries, so diagnosis used the exact client request, gateway source validation, pinned client source and guest logs. The cache-hint omission was the Dev Containers differential; moving only database data locations was the storage differential. No native-volume change or database readiness workaround was introduced.

The shipped Dev Containers change accepts only the advisory `cached` hint on structured bind mounts, using the existing VirtioFS implementation. Other nonempty consistency values and hints on volumes remain unsupported. The database recipes are disposable: their default image volumes still exist but are unused and removed during cleanup. Full Linux ownership semantics for persistent volumes, arbitrary modules, Dev Containers builds/Features and IDE attachment remain open. See [Testcontainers settings](TESTCONTAINERS.md) and [Dev Containers coverage](DEVCONTAINERS.md).

`make build` succeeded in **29.60s**, refreshed `bin/dockair`, and the executable reports **0.15.0**. The final native inventory contained only the pre-existing BuildKit builder; no test workloads or reapers remain. Strict formatting, documentation local-link checks and `git diff --check` pass. Pulled images remain cached. The existing user gateway was not restarted; restart it to load the new binary. The next roadmap item is Buildx Docker-driver integration.

## 0.14.0: Ryuk cleanup and automatic removal (2026-09-14)

`make check SWIFTNIO_STRICT=1` passed strict formatting and all **117 enabled tests** in **0.322s**, excluding compilation. Swift Testing reported 134 tests including seventeen skipped native suites. Seven new local tests cover restart-policy rejection with `AutoRemove`, retaining never-started containers, waiting for native teardown, registered exit-result lifetime, recovery after gateway shutdown, replaced-owner rejection, state-save failure after native deletion, anonymous-volume rollback/retry and shared-volume preservation, and Testcontainers' `tail=-1` form. Existing exit-observation tests now check retirement without discarding results held by live responses.

`make check FILTER='nativeDockerAutomaticRemoval|nativeTestcontainersRyuk|nativeTestcontainersNode|nativeInteractiveDockerCLI' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_TESTCONTAINERS=1 SWIFTNIO_STRICT=1` passed all **four native suites** in **17.491s**, excluding compilation. The Ryuk suite exercises Node.js **Testcontainers 12.1.0** and **Ryuk 0.14.0** after both normal client exit and SIGKILL, with a two-second reconnection timeout. It verifies removal of two session-labeled workloads, a volume mounted by one of them, an unused labeled network and Ryuk itself. Unrelated container, volume and network controls survive. The Docker CLI's foreground `run --rm` retains exact output and exit **17**, waits for removal, and leaves no container or anonymous volume. The existing Testcontainers scenario passes pre-start injection, explicit/concurrent automatic TCP/UDP, HTTP readiness, UDP echo, exec and explicit cleanup; the interactive suite passes stdin/EOF, output/status, PTYs, resize, detach/reattach and exec controls. Unrelated native BuildKit, DNS, Compose, sandbox and archive suites were not rerun.

The integration ledger identified three contract gaps:

| Reproduction | Evidence and correction |
| --- | --- |
| The initial Ryuk run returned `501` before creation. | The pinned Node client sets `HostConfig.AutoRemove=true`. DockAir now accepts it without a restart policy and reconciles removal after exit/teardown. Native socket forwarding already existed in the pinned runtime. |
| Ryuk started, but log readiness reported an ended stream. | A repeat with Testcontainers debug logging showed HTTP `400` for `tail=-1`; the VM had started successfully. This form now selects all logs. Both normal-exit and SIGKILL cleanup then passed, first with debug logging and again with it removed. |
| The `docker run --rm` control printed its output but returned `125`. | Docker requested `/wait?condition=removed`. Removal waits now register before start and retain the known exit result through metadata deletion; the same control returns `17`. |

The initial native harness had two Swift fixture-construction mistakes, corrected before its first runtime reproduction. Debug instrumentation is removed. Automatic removal stays in the gateway so normal containers retain observable logs/status until cleanup. Named volumes remain; shared anonymous volumes remain while referenced. Failed persistence retains metadata for retry. A gateway outage delays automatic removal and can exhaust Ryuk's separate API retries, so keep DockAir available during reaper cleanup. Custom Ryuk images, labeled built-image cleanup, broad modules and Dev Containers remain unverified. See [the current matrix](TESTCONTAINERS.md).

A final focused Ryuk run passed in **12.960s** after tightening the child-exit assertion to exact statuses **0** for normal exit and **137** for SIGKILL. `make build` succeeded in **21.70s**, refreshed `bin/dockair`, and the executable reports **0.14.0**. The final native inventory contained only the pre-existing BuildKit builder; test workloads and reapers were removed. Strict formatting and `git diff --check` pass. Pulled images remain cached. The existing user gateway was not restarted; restart it to load this version.

## 0.13.0: pre-start and stopped-container archives (2026-09-14)

`make check SWIFTNIO_STRICT=1` passed strict formatting and all **110 enabled tests** in **0.321s**, excluding compilation. Swift Testing reported 125 tests including fifteen skipped native suites. Nine new local tests cover APFS clone isolation and guarded publication; symlink, hardlink and replaced-inode rejection; complete initial-bundle publication without changing the image snapshot; changed bundle/configuration rejection; mounted/generated path restrictions; read-only upload rejection before helper creation; path-stat headers and helper command paths; cleanup on invalid input, import/cleanup/commit failures; and cancellation that keeps deletion serialized until helper shutdown finishes.

`make check FILTER='nativeStoppedContainerArchives|nativeDockerArchiveCopy|nativeTestcontainersNode' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_TESTCONTAINERS=1 SWIFTNIO_STRICT=1` passed all **three native suites** in **19.106s**, excluding compilation. Real Docker CLI checks read the image before first start, reject a malformed upload without changing created state, upload/download exact pre-start content, run the original command with exit **23**, copy after exit, preserve Docker state and logs, reject a stopped symlink source, and run again with the new content. The existing archive suite retains its 2 MiB binary, metadata, literal-filename, directory and rejection controls and now also downloads after stop. Testcontainers **12.1.0** retains explicit and concurrent automatic TCP/UDP ports, HTTP readiness, UDP echo, exec and post-start copying; each entrypoint now asserts its injected file before opening sockets. All helpers, workloads and staging are checked for cleanup. Unrelated native BuildKit, DNS, Compose, sandbox and terminal suites were not rerun.

The native reproduction first failed because a newly created Apple container has no `config.json` or rootfs bundle until bootstrap. Source tracing confirmed that it stores only `runtime-configuration.json` and references a shared image snapshot. Initial archive reads now clone that snapshot; successful uploads stage a complete bundle and exchange directories only after helper shutdown. The next control rejected the native configuration because Foundation distinguished a directory URL with a trailing slash; normalized filesystem-path comparison fixed that mismatch without relaxing filesystem-type checks. The complete pre-start/exited workflow then passed, and failed-publication controls preserve both the target and shared image. Local fixture compile errors were corrected before verification.

Stopped archives require same-volume APFS cloning and exclude mounted/generated paths. They never bootstrap the target, avoiding upstream log truncation and stale runtime-client cleanup for a bootstrapped-only stopped snapshot. Independent helper cleanup is awaited before guarded publication; native state checks and host filesystem replacement are not a transaction against external Apple CLI mutations. Crash recovery of helper/staging leftovers is not implemented. See [archive limits](COMPATIBILITY.md) and [the implementation](IMPLEMENTATION.md). Cleanup-helper support is the next Testcontainers milestone.

`make build` succeeded in **33.16s** and refreshed `bin/dockair`; its version command reports **0.13.0**. Final strict formatting and `git diff --check` pass. The native listing contains only the pre-existing BuildKit builder, with no test workloads or archive helpers. Pulled images remain cached. The existing user gateway was not restarted and must be restarted to load the new executable.

## 0.12.0: automatic host ports (2026-09-14)

`make check SWIFTNIO_STRICT=1` passed strict formatting and all **101 enabled tests** in **0.332s**, excluding compilation. Swift Testing reported 115 tests including fourteen skipped native suites. Seven new local tests cover dynamic request forms, `PublishAllPorts` and inherited exposures, malformed/unsupported input before resource creation, the 64-binding limit, TCP/UDP socket conflicts, existing native and persisted reservations, bounded exhaustion with rollback, eight concurrent creates, persisted inspection, deletion and failed-start stability. Suspended native creation verifies that probes remain held until completion and close after success, native failure, cancellation and state-save failure.

`make check FILTER='nativeDockerCLI|nativeDockerAutomaticPorts|nativeTestcontainersNode' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_TESTCONTAINERS=1 SWIFTNIO_STRICT=1` passed all **three native suites** in **14.441s**, excluding compilation. The new Docker CLI suite verifies `-P` with TCP/UDP exposures and loopback `-p 127.0.0.1::8080`, actual native configuration, `docker port`, exact HTTP responses, forwarding while the gateway is stopped, inspection after gateway recovery and unchanged ports after VM stop/start. The Testcontainers 12.1.0 scenario retains its explicit-port control and adds two concurrent dynamic TCP/UDP services, exact HTTP and UDP echo, exec streams/status, post-start copying and explicit cleanup. The existing native CLI suite also passed its lifecycle, images, networks, shared-volume and explicit-port checks. Optional builds were disabled; unrelated native BuildKit, DNS, Compose, sandbox, archive and terminal suites were not rerun.

Verification corrections were confined to the new tests. Inspection includes the fixture image's unpublished `80/tcp: null` entry; assertions now compare requested mappings and separately check that inherited exposure. The initial CLI workload exited 127 because Alpine did not include `httpd`; guest state/logs identified this after both URLSession and curl failed to connect. Switching to Python's HTTP server made the same CLI lifecycle scenario pass. One immediate socket rebind failed only in the concurrent full suite; the isolated four-mode cleanup test passed. The test now allows up to 200ms for rebind, accommodating transient descriptor copies during concurrent subprocess startup while still failing persistent retention.

Automatic ports are selected at creation from 49152–65535 and retained in schema-1 container configuration. Temporary probes close before Apple's later startup bind, so an external process can still take a selected or stopped port; native start reports the conflict and DockAir preserves the mapping. This is not atomic host-wide allocation. See [the compatibility contract](COMPATIBILITY.md) for search limits and recovery. Pre-start/stopped file transfer and cleanup-helper support remain the next Testcontainers tasks.

`make build` succeeded in **28.09s** and refreshed `bin/dockair`; its version command reports **0.12.0**. A final native listing confirmed no remaining `dockair-autoports-` or `dockair-testcontainers-` workloads. Test gateways and temporary resources were cleaned up; pulled images remain cached. The existing user gateway was not restarted and must be restarted to load the new executable.

## 0.11.0: Node.js Testcontainers compatibility (2026-09-14)

`make check SWIFTNIO_STRICT=1` passed strict formatting and all **94 enabled tests** in **0.331s**, excluding compilation. Swift Testing reported 107 tests including thirteen skipped native suites. Four new local tests cover Dockerode's duplicated create query options, rejection of conflicting/malformed copies, exec transport hints without changing guest stdin attachment, and wildcard addresses in port inspection. The binary transport test now checks both HTTP 101 and HTTP 200, TTY and framed output, and stdin half-close. Early stdin remains covered for Upgrade requests; legacy clients wait for response headers before sending raw input. HTTP shutdown coverage includes legacy raw attachments.

`make check FILTER='dockerode|inspectedPortBindings|upgradedSocket|shutdownClosesIdle|nativeTestcontainersNode' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_TESTCONTAINERS=1 SWIFTNIO_STRICT=1` passed all **seven selected tests** in **4.529s**, excluding compilation. The native test uses **Testcontainers 12.1.0**, **Node 26.2.0**, Apple Container **1.3.1**, and a private Docker HTTP gateway. It checks explicit ports, exact HTTP readiness/content, environment/resource settings, separate exec streams and exit code 7, file copying after startup, and explicit stop/removal. The client verifies its selected socket and DockAir runtime before creating resources. `npm ci --offline --ignore-scripts` also succeeded against the new dependency lock using the populated test cache.

`make test FILTER='nativeDockerCLI|nativeInteractiveDockerCLI' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container SWIFTNIO_STRICT=1` passed both existing native suites in **10.846s**, excluding compilation. These verify the Docker CLI's Upgrade path, foreground output/status, binary stdin/EOF, PTYs, resize, detach/reattach, interactive and ordinary exec, image operations, shared volumes, lifecycle and published HTTP ports. Optional Dockerfile builds were disabled; unrelated native BuildKit, DNS, Compose, sandbox and archive suites were not rerun.

`make build` succeeded in **31.35s** and refreshed `bin/dockair`; its version command reports **0.11.0**. The existing user gateway was not restarted. A final native listing found no remaining `dockair-testcontainers-` workloads, including those from failed reproductions.

The integration exposed four boundary mismatches, each retained in the reproduction sequence:

| Observation | Control and correction |
| --- | --- |
| Creation returned `501 option name` before native creation. | An ordinary create succeeded while the same request with echoed `name`/`platform` failed. Dockerode serializes its options into both query and body. Matching string echoes are now removed before validation; conflicts remain errors. |
| After that correction, the VM started but Testcontainers could not select a host port. | Explicit IPv4 inspection worked; omitted/empty addresses failed despite native publishing already using `0.0.0.0`. Inspection now reports that actual default. |
| HTTP readiness then passed, but exec returned `501 option stdin`. | Dockerode uses the lowercase field as a transport hint. Boolean `stdin`/`hijack` are accepted without changing the creation-time `AttachStdin`; malformed values and detached exec remain rejected. |
| After validation passed, Node exited with an unsettled exec promise. | Dockerode only registers an Upgrade callback when requesting Upgrade. DockAir's unconditional 101 bypassed its normal response callback. Raw replies now select 101 or 200 from the request, matching Docker's handshake. Both transport controls and the complete native workflow pass. |

The native harness owns cleanup when client startup fails before returning a handle; successful Testcontainers stop/removal leaves its gateway store empty. The user's gateway, Docker context and default builder were not changed. This is the [explicit-port Node.js workflow](TESTCONTAINERS.md), with Ryuk disabled. Dynamic ports, pre-start/stopped copying, automatic cleanup helpers, other language clients, general modules and Dev Containers remain open.

## 0.10.0: Buildx image loading (2026-09-14)

`make check SWIFTNIO_STRICT=1` passed strict formatting and all **90 enabled tests** in **0.306s**, excluding compilation. Swift Testing reported 102 tests including twelve skipped native suites. Four new local tests cover invalid/unsupported OCI layouts and query options, abandonment before import, the real Docker CLI loading a 2 MiB blob through the versioned HTTP route, gzip/quiet behavior, canonical archive preservation, streamed native errors, and staging lifetime during shutdown with and without an already-disconnected client. The shutdown fixture deliberately ignores cancellation and reads the archive only after release.

`make check FILTER='imageLoad|nativeBuildKitSessions' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_BUILD=1 SWIFTNIO_STRICT=1` passed all **five selected tests** in **8.367s**, excluding compilation. The native test uses Docker CLI **29.8.0**, Buildx **v0.37.1**, Apple Container **1.3.1**, a private Docker HTTP gateway and a separate BuildKit proxy. It retains no-cache context/secret and exact local-export coverage, loads an OCI export through `docker image load`, and verifies both explicit Buildx `--load` and remote-driver `default-load=true` with default provenance settings. Each loaded Alpine build runs as a real container and returns the expected context-derived file content.

`make build` succeeded in **31.09s** and refreshed `bin/dockair`; `bin/dockair --version` reports **0.10.0**. The existing user gateway was not restarted and must be restarted to load the new image-load route.

Temporary containers, imported tags, Docker configuration, builder registrations and both test gateways are cleaned up. Apple's shared builder/cache remain available; the user's Docker context and default builder were not changed. Imports are limited to OCI-layout archives, including BuildKit's Docker-export format. Legacy Docker archives without an OCI layout, Docker-driver integration, stopped-container copy and general Testcontainers/Dev Containers compatibility remain open. Unrelated native DNS, Compose, sandbox, terminal and archive suites were not rerun in this milestone.

## 0.9.0: native BuildKit remote sessions (2026-09-14)

`make check` passed strict formatting and all **86 enabled tests** in **0.301s**, excluding compilation. Swift Testing reported 98 tests including twelve skipped native suites. Four new local tests cover builder readiness without starting/reconfiguring it, twelve binary sessions using four concurrent clients (more than 2 MiB each, including stdin half-close and stderr isolation), the 32-connection limit, and shutdown drainage while exec startup is suspended, with and without a disconnected client.

`make check FILTER='buildKit|nativeBuildKit' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_BUILD=1 SWIFTNIO_STRICT=1` passed all **five selected tests** in **3.360s**, excluding compilation. The native test uses Buildx **v0.37.1**, an isolated Docker configuration, and Apple's shared builder. It verifies remote inspection; a no-cache Alpine build with context `COPY` and a required secret mount; exact local-export content; OCI export; native `container image load`; and inspection of the unique requested image tag. It removes the imported tag and temporary builder registration and stops its proxy, leaving Apple's builder/cache available.

The first concurrent byte-stream test stalled before reading input. A repeat reproduced it; the real native Buildx test passed. macOS denied debugger attachment, so temporary lifecycle-only probes traced the discrepancy: the bridge started before the accepted channel was active, and logging changed the timing enough to make all transfers pass. NIO can replace selector interests during registration after an early manual read, and `autoRead=false` prevents a replacement read. Starting the bridge in `channelActive` resolved the stall; the twelve-session test, shutdown cases, full local suite and native Buildx tests all passed afterward. Diagnostic probes were removed.

`make build` succeeded in **20.31s** and refreshed `bin/dockair`; `bin/dockair --version` reports **0.9.0**. The `buildkit --help` command exposes the separate socket option. No user Docker context or default Buildx builder was changed. The Apple Container service and its builder were started for native verification; the proxy itself requires an already-running builder.

The new endpoint supports Buildx's remote driver. Docker-driver sessions, automatic image loading/`--load`, stopped-container copy and general Testcontainers/Dev Containers compatibility remain open. Bootstrap-only stopped-container copying was source-investigated but not enabled because the pinned upstream path truncates logs and has incomplete cleanup for an already-stopped snapshot. Unrelated native DNS, Compose, sandbox, terminal and archive suites were not rerun in this milestone.

## 0.8.0: running-container archive transfer (2026-09-13)

`make check` passed strict formatting and all **82 enabled tests** in **0.286s**, excluding compilation. Swift Testing reported 93 total tests, including eleven skipped native tests. Six new fixture/contract tests cover path-stat encoding, literal paths, ownership checks, unsupported and malformed archives, canonical repacking without destination-root metadata, resource cleanup when a download response is abandoned, and explicit guest/missing/stopped-container errors.

`make test FILTER=nativeDockerArchiveCopy DOCKAIR_TEST_RUNTIME=/usr/local/bin/container` passed in **4.139s**, excluding compilation, against Apple Container 1.3.1 using Alpine and the real Docker CLI. It copies a 2 MiB binary payload in both directions, preserves mode `0751` and a fixed modification time, keeps `/tmp` at mode `1777`, copies nested directories, handles `/.` directory contents and filenames containing quotes and shell syntax, and rejects missing sources, directory/file replacement, symlinks and stopped-container transfers. Direct API uploads additionally verify `noOverwriteDirNonDir` and existing symlink-ancestor rejection inside guest preflight. The workload runs as UID 1000 while archive helpers explicitly use guest root. Temporary containers and staging directories are cleaned up.

The first native upload stalled in the guest manifest reader. Repeating outside the sandbox reproduced the same failure. Guest process inspection located the wait in the preflight shell, and a focused macOS reproduction showed `FileHandle.readabilityHandler` delivering regular-file bytes without an EOF event; the pipe control delivered both bytes and EOF. Archive stdin now uses the existing cancellable `ConsoleSession` pipe. The complete native round-trip suite then passed in **3.839s**, excluding compilation.

`make build` succeeded in **30.38s** and refreshed `bin/dockair`; `bin/dockair --version` reports **0.8.0**. The existing user gateway was not restarted and must be restarted to load the updated executable.

BuildKit sessions, stopped-container copy, utility-free images, and general Testcontainers/Dev Containers compatibility remain unverified and unsupported. This follow-up does not rerun unrelated native DNS, Compose, stress or sandbox suites.

## Lifecycle cleanup follow-up (2026-09-12)

The initial three regression tests failed against 0.7.0: deleting a container retained its pending exec session and console, exec start accepted replaced native ownership, and superseded exit results remained reachable after deletion. The same tests pass after the cleanup changes.

Eight tests in `LifecycleCleanupTests.swift` now cover deleted-container name reuse, a delayed HTTP upgrade after deletion, ownership changes before and after exec-start acceptance, cancellation and drainage of running execs, cancellation during an unresponsive native startup, waiter retention across 1,000 later runs, first-start binding for future waiters, and release when a wait response is abandoned. Ownership restoration provides the positive execution control; existing observation-recovery tests verify that reconnect still clears an interrupted wait.

`make check` passed strict formatting and all 76 enabled tests in 0.288s, excluding compilation. Swift Testing reported 86 total tests, including ten skipped native tests.

`make test FILTER='nativeDockerCLI|nativeInteractiveDockerCLI|nativeGatewayRestartRecovery|nativeSupervisionAndCompose|nativeExitObservationSurvivesDelayedConsumer' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container SWIFTNIO_STRICT=1` passed all five selected native suites in 22.139s, excluding compilation, against the running Apple Container 1.3.1 service. This checks real Docker exec streams and TTYs, gateway recovery, Compose and restart-policy waits, health transitions, and delayed consumption of short-lived exit results. Native suites cleaned up their temporary workloads; the existing user gateway was not restarted. Optional Dockerfile builds and the four-gateway stress suite were not enabled for this follow-up.

`make build` succeeded in 19.83s and refreshed `bin/dockair`. A running gateway must be restarted to load the updated executable.

## 0.7.0: multiple networks and caller-scoped DNS

Verified on **2026-09-11** with Docker CLI **29.8.0**, Compose **5.5.1**, Apple Container **1.3.1**, and the same host/toolchain as 0.6.0 below.

The final `make check SWIFTNIO_STRICT=1 DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_BUILD=1 DOCKAIR_TEST_STRESS=1` passes strict formatting and **all 78 tests** in **74.400s**, excluding compilation. This includes **ten native suites**, both Dockerfile builds and all **48 immediate-exit guests**. The multi-network suite passes in **74.400s**, the existing DNS/Compose suite in **74.145s**, supervision/Compose in **63.489s**, terminal coverage in **39.312s**, and gateway recovery in **35.486s**. No SwiftNIO late-shutdown diagnostic occurred. Two transient helper-readiness timeouts recovered before their DNS suites passed.

`make build` succeeds in **21.18s** and `bin/dockair --version` reports **0.7.0**. The existing user gateway was not restarted.

The focused `make check FILTER='nativeMultipleNetworks|multipleNetwork|serviceDiscovery' DOCKAIR_TEST_RUNTIME=/usr/local/bin/container` run passes all **eight tests** in **30.800s**, excluding compilation. The new native suite passes in **30.799s**.

- The [multiple-network Compose example](../examples/compose-multinet/README.md) starts two HTTP services on separate networks and a client attached to both. Client health reaches both endpoint aliases; each single-network service receives NXDOMAIN for the other service's alias. A shared alias returns both addresses to the dual-network client and only the local address to a single-network caller.
- Inspection matches both native attachments. Repeated `compose up` keeps workload IDs; helper restart, gateway recovery, Compose stop/start and down pass. Resolver files and helpers are removed with their owned resources.
- A separate workload starts with **four distinct native network interfaces**. A request for five endpoints is rejected before creating workload or helper resources or changing persisted state.
- Fixture checks cover names and full network IDs, explicit and deterministic default primary selection, endpoint aliases, duplicate and mismatched references, mixed managed/built-in networks, replaced secondary-network ownership, and in-use network deletion. DNS checks reject incomplete, replaced or ambiguous memberships from combined views.
- `docker network connect` and `disconnect` return explicit `501` errors without changing attachments. Apple Container 1.3.1's public client exposes attachment configuration at creation but no attachment-update operation; changing the list requires recreation.

The initial eight-interface boundary test failed during native bootstrap with `VZErrorDomain Code=2`: the number of network devices exceeded the supported maximum. A direct native control, without managed DNS or Compose, repeated that failure at eight and five interfaces; three and four started successfully with matching inspected counts. The controls completed in **3.205s** and removed their resources. DockAir now caps creation at four, the verified boundary for this runtime. The failure reaches `VZVirtualMachineInstance.toVZ`, which maps each attachment to a network device before calling `validate()`. Apple's [network-device documentation](https://developer.apple.com/documentation/virtualization/vznetworkdevice) requires validation against host capabilities; the public SDK does not expose a network-device-count limit getter.

The new DNS behavior uses CoreDNS source-address views, with one helper per network selected as a workload's primary. Discovery scopes do not enforce network traffic isolation, and updates retain the existing convergence and offline limits. See [SERVICE_DNS.md](SERVICE_DNS.md) and the [Compose matrix](COMPOSE.md).

## 0.6.2: health timeouts and terminal timing

Investigated on **2026-09-11**, using Docker CLI **29.8.0** (build `88096ef005`), Apple Container **1.3.1** and the same host/toolchain as 0.6.0 below.

The final **0.6.2** `make check SWIFTNIO_STRICT=1 DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_BUILD=1 DOCKAIR_TEST_STRESS=1` passes strict formatting and **all 74 tests** in **73.023s**, excluding compilation. This includes **nine native suites**, both Dockerfile builds and all **48 immediate-exit guests**. The terminal suite passes in **34.936s**, supervision/Compose in **62.020s**, and recovery in **32.423s**. No SwiftNIO late-shutdown diagnostic occurred. One transient DNS helper-readiness timeout recovered before its suite passed.

`make build` succeeds in **43.34s** and `bin/dockair --version` reports **0.6.2**.

DockAir previously charged native exec setup and launch against `Healthcheck.Timeout`. A fixture with **200ms startup**, an immediately successful command and a **50ms probe timeout** failed in **0.058s**, cancelling the exec before it started. The existing execution-timeout control passed. This reproduces a timing-contract error independently of native VM load or health filtering.

Health checks now use a separate **30s exec-start deadline**, then measure the configured command timeout from the runtime's started notification using a monotonic clock. This follows [Docker's health-check implementation](https://github.com/moby/moby/blob/v28.5.2/daemon/health.go#L99-L120). Startup timeout, command timeout and external cancellation all await exec cleanup. The startup budget is distinct from `StartPeriod`, which still controls failure accounting. The delayed-start regression passes in **0.215s**; focused checks also cover startup timeout, cancellation in both phases, bounded output and command timeout.

The original terminal failure was reproduced by temporarily holding the initial **24×80 resize HTTP response for three seconds**. Docker's [`MonitorTtySize`](https://github.com/docker/cli/blob/master/cli/command/container/tty.go) sends that initial request before subscribing to `SIGWINCH`; a prompt can already be visible during this gap. The harness changed its host PTY to **37×111** and sent its only notification before the subscription existed.

| Terminal experiment | Result |
| --- | --- |
| Twenty alternating resizes without injected delay | Passes in 9.995s |
| Held initial response, original notification behavior | Fails in 20.733s with the same cursor-query/wrapped-command/resize-marker timeout as 0.6.1 |
| Guest inspection after failure | Both `/dev/pts/0` and `/dev/console` remain 24×80; the shell is executing its size-wait loop |
| Same held response, repeat notification until guest acknowledgment | Passes in 21.427s, retaining the original 15s acknowledgment deadline |

The guest evidence rules out corrupted shell input in the controlled failure. The harness now repeats `SIGWINCH` while awaiting the size marker and exercises three alternating sizes. The same handling covers interactive exec. Cursor-position queries remain unanswered; they were a symptom in the recorded output, not the cause of this reproduction. Guest process and PTY-size diagnostics accompany future terminal timeouts. The temporary response delay was removed; no terminal runtime behavior changed. Docker clients can still miss a window change during their initial resize; another window change sends a fresh notification.

The initial unmodified full stress run passed all 71 tests in 78.834s, and a focused supervision/terminal/stress run passed in 39.702s. An earlier complete run after the health fix also passed all **74 tests** in **71.397s**, with the examples' original one-second health timeouts. Native health failures did not recur during this investigation: the fixture proves the timeout mismatch, but does not establish that every historical unhealthy result had that cause.

## 0.6.1: early exit observation and native timing coverage

Investigated on **2026-09-10–11**, using the same host and runtime versions as 0.6.0 below.

The standard native-enabled `make check SWIFTNIO_STRICT=1 DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_BUILD=1` passes strict formatting and **70 executed tests**, including **eight native suites** and both Dockerfile builds, in **45.654 seconds** excluding compilation. Swift Testing reports 71 registered tests with the extra stress test skipped. No SwiftNIO late-shutdown diagnostic occurred.

The final focused check on **2026-09-11**, selecting `native(ConcurrentShortRuns|ExitObservationSurvivesDelayedConsumer)` with the native and stress opt-ins, passes all **48 immediate-exit runs** plus the delayed-consumer regression in **32.538 seconds**. `make build` succeeds; `bin/dockair --version` reports **0.6.1**.

Concurrent stress reproduced the short-run Docker wait EOF. The captured native state was `stopped`, with no saved exit code and an observation error of `no runtime client exists: container is stopped`. DockAir previously registered its native wait only after start, terminal setup, inspection and metadata persistence. Apple can tear down the runtime during that gap, leaving no client from which to obtain the exit code.

The adapter now submits the native wait before start on the same dedicated XPC connection and retains the reply for later consumers. Container starts, exec and sandbox execution share this path. Recovered runs submit observation when their process handle is acquired. Cancelling or dropping observation closes only its connection; it does not kill the guest. No exit status is inferred from a stopped snapshot.

`nativeExitObservationSurvivesDelayedConsumer` makes the failure deterministic by withholding consumption until Apple's snapshot reports the VM stopped. It failed before the fix with the same native error in 2.976s, then passed in 2.883s, returning **37** twice from the retained result. The concurrent stress test also passed all 48 immediate exits after the fix. Existing gateway recovery checks cover graceful shutdown and SIGKILL while a TTY remains alive.

The two-second sandbox test incorrectly required guest output before timeout. Its budget covers image preparation, VM creation, bootstrap and process start. Pre-pulling an image does not bound those native operations. The existing cancellation path can therefore correctly return `DeadlineExceeded` without delivering output.

| Experiment | Result |
| --- | --- |
| Original complete concurrent suite | Reproduced the missing-marker assertion; all other tests, including both builds, passed |
| Isolated sandbox with temporary phase timing | Process start returned at 0.624s, complete marker arrived at 0.634s, deadline returned at 2.144s; cancellation and cleanup passed |
| Concurrent suite plus 48 immediate-exit guests, same phase timing | Process start returned at 2.815s with cancellation already set; deadline returned at 5.594s after cancellation work. The missing-marker assertion reproduced |
| Separate ready-then-cancel sandbox under that load | Complete marker arrived at 5.311s; explicit cancellation and cleanup passed |
| Four independent gateways, twelve immediate exits each | All 48 runs returned the expected 0, 7 or 23 through Docker wait and inspection, retained their output, and were removed |

macOS denied debugger attachment, so phase timing and the native source path supplied the differential. The cancelled start path intentionally skips output pumping and kills the guest. The timing probes were removed after identifying the test assumption. The deadline check now permits expiration during startup and verifies cleanup immediately afterward. A separate check still requires guest readiness before cancellation; it accumulates output across callback boundaries.

`nativeConcurrentShortRuns` retains the bounded opt-in stress regression with native-state and observation-failure diagnostics. Run it alone, or alongside the complete concurrent suite:

```sh
make check FILTER=nativeConcurrentShortRuns \
  DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_STRESS=1

make check SWIFTNIO_STRICT=1 DOCKAIR_TEST_RUNTIME=/usr/local/bin/container \
  DOCKAIR_TEST_BUILD=1 DOCKAIR_TEST_STRESS=1
```

The stress test starts four independent private gateways and up to four additional workload VMs concurrently. Each case removes its resources; pulled images remain cached. It is disabled unless both native runtime and stress opt-ins are supplied. These observations establish no fixed startup or cleanup latency guarantee.

The combined full-suite-plus-stress configuration is **not a clean verification gate yet**. Two post-fix runs passed all **96 short-run cases**, but one failed the existing Compose worker health dependency and the other timed out waiting for the terminal harness's resize marker. A pre-fix stress run also observed a healthy-filter assertion change after an earlier healthy inspection. Their causes remain unconfirmed; no health or terminal fix is claimed. Probe-history diagnostics now accompany supervision failures. The normal full suite passes with the original health and terminal settings. These additional load-sensitive checks remain a follow-up investigation.

The follow-up investigation and changes are recorded in **0.6.2** above.

## 0.6.0: service DNS and network aliases

Verified on **2026-09-10** with Apple Container **1.3.1**, Docker CLI **29.8.0**, Compose **5.5.1**, macOS **26.6.2** and Xcode Swift **6.3.3**. The complete `make check SWIFTNIO_STRICT=1 DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_BUILD=1` run passes strict formatting and **69 Swift tests**, including **seven native suites** and both Dockerfile builds, in **43.632 seconds** excluding compilation after the final mount-path correction. No SwiftNIO late-shutdown diagnostic occurred. `make build` succeeds and `bin/dockair --version` reports **0.6.0**.

- A default-network Compose project creates its DNS helper and reaches the HTTP service by `web` and `api.internal`. Repeated `up` keeps workload IDs; health-gated startup, stop/start and `down` work.
- Two networks use the same `web` alias for different servers. An alias present only on the other network returns NXDOMAIN. Shared aliases return both live IPv4 addresses. Stops, removals and restarts update the table.
- UDP and TCP lookups pass. Local AAAA queries return NOERROR with zero answers; external `example.com` lookup forwards successfully.
- The helper restarts with a different IPv4 address while workloads remain running. Their read-only resolver files update in place and queries recover. Gateway restart preserves the existing helper run. Network removal cleans up its helper.
- A separate native check verifies resolver-file updates for a non-root workload with a read-only root filesystem. Unit checks verify stable file identity, symlink/hard-link rejection, names, membership, ownership and helper replacement protection.
- Resolver protection covers tmpfs, bind and volume mounts, including paths containing `.` or `..`. A failing regression exposed macOS host symlink resolution in guest mount destinations; guest paths now normalize lexically, and explicit mounts still override matching image volumes.

The implementation uses one **256 MiB, one-vCPU CoreDNS 1.14.7 VM per used managed network**. Record updates take a few seconds; offline helpers retain their last published records. See the [DNS contract](SERVICE_DNS.md) and [Compose matrix](COMPOSE.md).

The final run logged a transient helper-readiness timeout; retry recovered service and the DNS suite completed successfully.

The first expanded concurrent run also hit a sandbox startup assertion (the two-second deadline expired before its output marker) and an EOF while waiting for a short-lived built container. Both tests then passed together, and the complete concurrent rerun passed all 69 tests. Their causes remain unconfirmed; no lifecycle fix is claimed. Native failure diagnostics were retained for follow-up investigation under concurrent load.

Those two follow-ups are investigated and corrected in **0.6.1** above.

## 0.5.1: HTTP shutdown drainage

Verified on **2026-09-10** with Apple Container **1.3.1**, Docker CLI **29.8.0**, Compose **5.5.1**, macOS **26.6.2** and Xcode Swift **6.3.3**. `make check SWIFTNIO_STRICT=1 DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_BUILD=1` passes strict formatting and **60 Swift tests**, including **five native suites** and both Dockerfile builds. Tests completed in **24.9 seconds**, excluding compilation. No SwiftNIO late-shutdown diagnostic occurred; strict mode makes that condition fatal. `make build` succeeds and `bin/dockair --version` reports **0.5.1**.

- A held image pull reproduced premature shutdown with both a connected client and a client that had already disconnected. Both cases failed before the fix, and a repeat emitted the same two SwiftNIO diagnostics recorded in 0.5.0. A completed-pull control passed, isolating the failure to response work that outlives socket closure.
- The regression now covers four cases: streaming pulls and ordinary image-list responses waiting before headers, each with and without prior client disconnect. Shutdown stays pending until the fixture runtime returns, then completes and removes the socket.
- A real Unix-socket test closes idle connections, partial request bodies, events, following logs, a half-closed terminal attachment, a pre-start attachment and a container wait. It also races new ping connections against shutdown, verifies the stop API response and four concurrent stop callers, and confirms the running container survives.
- The native recovery suite checks clean SIGTERM exit and explicitly rejects the original diagnostic in the gateway log. SIGKILL recovery, persistent TTY input, resize, exit observation, Compose supervision, volumes, networking and sandbox cancellation all pass.

The defect was a lifetime mismatch: closing a socket cancels its Swift task, but does not wait for a suspended native call to return. `GatewayServer.stop()` previously shut down the event loops while that task could still write or close its channel. The server now tracks sockets and request tasks independently, closes admission on shutdown, and drains both before stopping SwiftNIO. This also covers server-start failure cleanup. A native call that ignores cancellation can delay graceful shutdown until it returns; running containers remain alive.

Service DNS and network aliases were the next compatibility milestone and are implemented in 0.6.0 above.

## 0.5.0: restart supervision, health checks and a Compose subset

Verified on **2026-09-10** with Apple Container **1.3.1**, Docker CLI **29.8.0**, Docker Compose **5.5.1**, macOS **26.6.2** and Xcode Swift **6.3.3**. `make check DOCKAIR_TEST_RUNTIME=/usr/local/bin/container DOCKAIR_TEST_BUILD=1` passes strict formatting and **58 Swift tests**, including **five opt-in native suites** (53 default tests). The complete native-enabled run took approximately **24.0 seconds** with cached images, excluding compilation. `make build` succeeds; `bin/dockair --version` reports **0.5.0**.

- The real Compose plugin starts the two-service [example](../examples/compose-dockair/README.md), waits for a `service_healthy` dependency, reads a shared file through a read-only volume, reports health, and preserves container IDs on repeated `up`. Stop/start and `down -v` pass; the latter leaves no test containers or volumes in its metadata.
- A native `on-failure:2` container executes three runs. `docker wait` returns its final exit **7** and immediate inspection reports **`2 exited 7`**.
- Explicit native health checks transition from unhealthy to healthy after creating a readiness file. Health filtering finds the container. A separate native probe with a **100ms** timeout cancels its long-running exec while the container remains running.
- A real Dockerfile with `HEALTHCHECK` is built through the classic build API. Image inspection preserves its test command, the inherited check runs and recovers, and `--no-healthcheck` removes health state. The original native Dockerfile/entrypoint build test also passes.
- New contract coverage validates restart and health options before resource creation, retry limits including failed native starts, backoff, manual stop/start, startup policy differences, ownership checks, pending retries during native teardown, inherited overrides and disabling checks, startup grace, bounded history/output, cancellation, health filtering/recovery and stale result rejection.
- All previous native lifecycle, sandbox, terminal and SIGKILL/SIGTERM recovery checks pass alongside the new suite.

Three integration details were corrected during verification. An isolated Docker config initially hid the installed Compose plugin; the harness now copies only plugin search directories, preserving credential isolation. The first health formatter emitted a time without its date, which Compose correctly rejected; a focused parsing regression now verifies full RFC 3339 timestamps. Under concurrent native testing, `docker rm` immediately after `docker wait` exposed Apple's delay between process exit and VM teardown. A deterministic fixture reproduces that ordering; unforced removal now waits up to five seconds for the same owned native run to stop and retains the runtime's unforced deletion check.

A fixture with a future native start timestamp also exposed incorrect grace scheduling when `StartPeriod` is zero. Zero now explicitly disables grace, independent of clock skew; the original fixture case passes. Probe output remains within 4096 UTF-8 bytes even for binary input.

The passing concurrent run emitted **two SwiftNIO shutdown diagnostics** about scheduling work after an event loop had shut down during the gateway recovery suite. They did not fail the tests. This transport follow-up is resolved in **0.5.1**, as recorded above.

Test containers, networks, Compose volume data and test image tags were cleaned up. Pulled base images and Apple's native builder cache remain. The Compose matrix is limited to `network_mode: none`; service DNS and aliases remain the next compatibility milestone. See [COMPOSE.md](COMPOSE.md) and [COMPATIBILITY.md](COMPATIBILITY.md).

## 0.4.0: gateway restart recovery

Verified on **2026-09-09** with Apple Container **1.3.1**, Docker CLI **29.8.0**, macOS **26.6.2** and Xcode Swift **6.3.3**. `make check DOCKAIR_TEST_RUNTIME=/usr/local/bin/container` passes strict formatting and **45 Swift tests**, including **four opt-in native suites** (41 default tests). The combined run completed in approximately **15.0 seconds** with cached images. `make build` succeeds and `bin/dockair --version` reports **0.4.0**. Dockerfile builds were not re-run for this update.

- A separate gateway process starts a real interactive shell, is killed with **SIGKILL**, and restarts against its persisted data. The same native start survives; reattached stdin works and the guest terminal resizes to **43×113**.
- A second, graceful **SIGTERM** shutdown preserves that shell again. After reattachment, `exit 29` is returned by `docker wait` and inspection; the terminal FIFO is removed.
- A managed container started through Apple's CLI is discovered by periodic reconciliation. A native stop completes its Docker wait, and the Docker events subscriber receives both `start` and `die`.
- A container that exits **31** while the gateway is absent remains explicitly unknown after startup (`ExitCode: -1`, wait `501`). Recovery does not fabricate a missed exit code.
- Contract tests cover restored waits/resizing, one observer per run, stale completion rejection, native ownership mismatch, interrupted wait recovery, persistent FIFO descriptors, and rejection of missing/replaced/symlink input paths.
- Existing native foreground, binary stdin/EOF, interactive run/exec, detach/reattach, lifecycle, networking, volume and sandbox cancellation tests pass alongside recovery.

The native recovery test exposed a state transition mismatch: Apple's wait returned **29** while its snapshot still reported the VM as running during teardown. The saved result was correct, but Docker inspection temporarily showed `ExitCode: 0`. A confirmed exit now takes precedence for the matching start in Docker inspection, listing, info counts and wait conditions. The contract test deliberately holds the native snapshot in `running` after delivering an exit, and the native test verifies immediate inspection after `docker wait`.

The first baseline run also exposed intermittent metadata-lock retention during concurrent process launches. A deterministic descriptor-duplication regression reproduced the same shared open-file-description lifetime as fork. `O_CLOEXEC` does not cover the interval before exec; Store now explicitly unlocks before closing. Both the new regression and the existing locking tests pass.

Native suites removed their test containers and networks. Pulled images remain cached. Terminal recovery applies to TTY input created by 0.4.0 after a successfully saved start; ordinary stdin, older stdin pipes, exec recovery, native VM loss and historical event replay remain outside this contract. See [COMPATIBILITY.md](COMPATIBILITY.md).

## 0.3.0: foreground runs and interactive terminals

Verified on **2026-09-09** using macOS **26.6.2**, Xcode Swift **6.3.3**, Docker CLI **29.8.0**, and Apple Container **1.3.1**. `make check DOCKAIR_TEST_RUNTIME=/usr/local/bin/container` passes strict formatting and **all 39 Swift tests**, including the three opt-in native suites. The default suite contains 36 tests. The combined native-enabled run completed in approximately **13.0 seconds** with cached images. `make build` produces the optimized release binary, which reports **0.3.0**.

- Foreground `docker run` drains output from short-lived containers and preserves exit code **23**. `docker logs` remains available after exit.
- Piped `docker run -i` and `docker exec -i` transfer **128 KiB** of binary stdin through the native runtime, honor EOF, and drain output. Exec preserves exit code **7**.
- Real controlling pseudo-terminals exercise `run -it`, shell input, initial sizing, resize to **37×111**, Ctrl-C, split Ctrl-P/Ctrl-Q detach, custom Ctrl-X/Ctrl-Y detach, reattach, and exit code **19**. `run -t` without stdin produces raw terminal output.
- Interactive exec exercises shell input, resize to **41×109**, output, and exit code **17**, while the parent container remains running.
- A socket-level test sends **1 MiB** of binary input, including bytes coalesced with the HTTP upgrade request, and verifies half-close handling and raw TTY versus Docker-framed ordinary output.
- Default regressions cover split detach sequences, invalid dimensions, dimensions supplied during exec creation, closed stdin without SIGPIPE, and large short-lived foreground output.
- Existing native Docker lifecycle, networking, volume, exec, sandbox deadline, and cancellation checks pass alongside terminal tests. Dockerfile builds were not re-run for this update; their earlier validation is recorded below.

The first concurrent native run exposed a descriptor-ownership error: Apple's XPC file-handle serializer closes the supplied descriptor without invalidating the caller's `FileHandle`. Later cleanup could close a reused socket, causing an NIO `EBADF` crash. Native stdio now transfers duplicate descriptors with non-owning wrappers; a focused regression proves that the original descriptor remains valid. The native log descriptor receives an owning wrapper. A separate child-process regression reproduced a retained metadata lock; `daemon.lock` now uses `O_CLOEXEC`.

The Ctrl-C harness waits for the guest child to signal readiness before interrupting it, avoiding a race with shell process startup. Docker 29.8.0 may return **1** when `docker attach` recognizes its detach keys locally; the test accepts that client behavior and verifies that the container stays running and accepts another attachment.

The successful native suites removed their temporary containers and networks. The three stopped containers left by the initial crashed run were also removed. Pulled images remain cached.

Container output uses Apple's persistent combined stdout/stderr log. Non-TTY exec preserves separate streams. Stdin attachment depends on the gateway that started the container, and restart reconciliation remains a compatibility limit. See [COMPATIBILITY.md](COMPATIBILITY.md).

## 0.2.2: lifecycle honesty and contract mismatches

Verified on 2026-09-09. Strict formatting and **31 default Swift tests** pass (native suites remain opt-in and were not re-run).

Start registers an exit monitor even if `state.json` cannot be written. `/wait` reads an in-memory completion table so a persist failure cannot hang. Store records whose native VM is gone list and inspect as `dead`. `GET /info` reports a real image count. Image `dangling` filters untagged digest names. Push `?tag=` replaces the tag instead of appending it. Kill of a stopped container is `409`. Network delete refuses in-use networks. Invalid container name-filter regex is `400`. `linux/amd64` enables Rosetta. Mutation-gate release is deferred; build extraction and log tailing no longer pin the Gateway actor.

## 0.2.1: terminal-originated runs and pull progress

Verified on 2026-09-08 with Docker 29.8.0 and Apple Container 1.3.1. Strict formatting and **22 default Swift tests** pass; this update adds three regression tests.

Docker includes nonzero `HostConfig.ConsoleSize` metadata when invoked from a terminal, even with `run -d` and `Tty: false`. The old validator rejected those dimensions with `501 terminal sizing`. Earlier Docker integration tests used pipes, which sent zero dimensions and missed this case. The corrected validator accepts well-formed dimensions while still rejecting TTY requests and malformed sizes. A real 32×120 pseudo-terminal run succeeded, native inspection confirmed the container was running, and logs contained `DockAir works`.

Pull progress now forwards aggregate byte and completed-blob counts from Apple's XPC callbacks as Docker `progressDetail` messages. A bounded latest-update buffer and one publisher coalesce frequent callbacks. A regression test holds image pulling open until the HTTP client sees progress, proving that updates reach the client before completion. A fresh `busybox:1.37.0` pull displayed its first progress bar at about 1.8 seconds and continued through 17.33 MB / 52 blobs before completing at about 29.5 seconds. Upstream totals can grow as manifests reveal more content.

The 0.2.1 release was built and the user's gateway restarted on its existing socket. Test containers and the temporary test gateway were removed; the user's Apple Container service remains running.

## 0.2.0 foundation validation

Verified on **2026-09-08** using macOS **26.6.2**, Apple Silicon, Xcode Swift **6.3.3**, Docker CLI **29.8.0**, and Apple Container **1.3.1** (commit `a9a62e2`).

DockAir's CLI, gateway, runtime adapter and tests are Swift. Native lifecycle, image, networking, exec and sandbox operations use XPC. Builds invoke Apple's Swift CLI.

Apple's signed, notarized release package was unpacked into a temporary directory and run with a separate temporary data directory. No global Docker socket or Docker context was replaced.

## Passed

- `make check`: strict Swift formatting plus **19 default tests**. Two additional native suites are opt-in.
- `make build`: optimized arm64 Swift release in `bin/dockair`. The release binary passes background start, status, doctor, environment, stop, Docker exec, native `--init` configuration and the sandbox profile checks.
- Default coverage includes real Docker API negotiation over a private Unix socket, request validation, large integer preservation, concurrent create serialization, metadata persistence/rollback/locking, prototype-state migration, volume ownership, socket file/symlink protection, tar validation and log tailing.
- A missing daemon socket returns an error without an NIO promise leak or crash.
- One hundred short subprocesses finish without losing their termination notification. A separate test verifies live output arrives before process exit and another verifies the subprocess deadline.
- Both native suites pass with `DOCKAIR_TEST_BUILD=1`: real Docker workflows and sandbox cancellation.
- Native Docker checks cover API negotiation, info, image pull/list/inspect, labeled volumes, detached run, CPU/memory settings, inspect, list, logs, stop/start and removal.
- Real exec preserves separate stdout/stderr and exit code **7**.
- Two simultaneous microVMs share one volume. The reader's mount rejects writes; in-use volume deletion is refused.
- Network create/inspect/remove and a published loopback HTTP port returning the expected response body.
- A process exiting **23** is reported correctly by both `docker wait` and container inspection. Docker's pre-start `next-exit` registration succeeds.
- A Dockerfile build, image inspection, default entrypoint/command execution, explicit entrypoint reset, tagging and image removal.
- The sandbox profile verifies a read-only script mount and blocked outbound networking.
- Native sandbox deadline and task cancellation checks complete and remove their VMs. CLI checks return **124** for a two-second execution budget and **130** for SIGINT, followed by an empty sandbox-container listing. The warmed deadline check took about **2.26 seconds**, including cleanup.

The native suites completed in approximately **15.9 seconds** with cached images. These timings describe a particular warmed run, not latency guarantees.

## Runtime compatibility corrections

Apple Container 1.3.1's Swift package needs three adapter-level corrections:

- Supply the matching vminit **0.42.0** default when upstream package consumption produces `vminit:latest`.
- Assign `Flags.Management.useInit` explicitly because its full initializer omits the assignment.
- Encode process-kill signals as strings over XPC. Upstream `ClientProcess.kill` sends an integer, while its server requires a string; without this correction, sandbox cancellation cannot kill the guest.

The latter mismatch was reproduced by a failing deadline check and verified after the correction with real cancellation tests. Sources: [client process implementation](https://github.com/apple/container/blob/1.3.1/Sources/Services/ContainerAPIService/Client/ClientProcess.swift), [server signal decoding](https://github.com/apple/container/blob/1.3.1/Sources/Services/ContainerAPIService/Server/Containers/ContainersService.swift).

## Host networking observation

Earlier runs encountered `No route to host (errno: 65)` in Apple's port-forwarding helper. The same workload failed through Apple's own CLI while direct guest-IP HTTP worked. Later checks succeeded through both the native control and DockAir; System Settings showed Local Network access enabled for `container-runtime-linux`. No DockAir port-mapping change was needed. The precise cause of that transient host/runtime failure was not established.

Published ports rely on Apple's runtime helper and macOS local-network access. See [Apple's local-network privacy implementation](https://github.com/apple/container/blob/1.3.1/Sources/ContainerOS/LocalNetworkPrivacy.swift).

## Verification boundaries

Private-registry credential forwarding, remote pushes, general Compose, Buildx, Testcontainers, Dev Containers, memory ballooning, filesystem notification forwarding and GPU access were not certified. See [COMPATIBILITY.md](COMPATIBILITY.md) for the implemented contract and [IMPLEMENTATION.md](IMPLEMENTATION.md) for architecture.

## Repeat

```sh
make check
make build
container system start
container image pull python:3.12-alpine
DOCKAIR_TEST_BUILD=1 make test-native
bin/dockair sandbox examples/ai-sandbox/verify_profile.py
```

Native tests remove their own containers and networks. Pulled images and Apple's builder cache remain in the selected runtime. Stop the builder with `container builder stop` when it is no longer needed.

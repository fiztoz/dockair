# Swift verification record

## Unused-network prune and ownership-checked network removal (2026-10-21)

**Implemented:** `POST /networks/prune` / `docker network prune` removes DockAir-created custom networks, under the mutation gate and through the shared network removal path; the default bridge is never a candidate. Networks referenced by any DockAir container record (created, stopped or running) or attached to any native Apple container, including ones started outside DockAir, are retained; the network's own service DNS helper is excluded and removed with it. Moby prunes networks used only by stopped containers; DockAir retains them because Apple attaches networks at creation. Filters are `label`, `label!` and `until` with container prune semantics (inclusive persisted creation time; unknown or malformed times retained). Other filters return `501` and bodies/other query parameters/bad values `400`, all before deletion. The response is `{"NetworksDeleted": [names]}` in stable order, with no `SpaceReclaimed`. One `network destroy` event is emitted per network. Errors stop the batch (`network prune stopped after N completed removals: ...`) without restoring earlier removals. Hardening applies to `docker network rm` too: native deletion requires DockAir's `io.dockair.id` label, so a network replaced outside DockAir under the same name is left running while only the stale record and DNS helper are removed; previously any same-named native network was deleted. `network rm` now also returns `409` for an attached native container outside DockAir. Candidate scope, filters and response shape were checked against pinned [Moby 26.1.0 prune](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/prune.go), not executed against a live Moby engine. Only image prune remains unsupported; `docker system prune` can complete its container, network and volume steps before failing at the image step.

### Short regression evidence

- `NetworkPruneTests.swift` covers candidate selection with retention of networks referenced by a never-started container record and of networks with a native container started outside DockAir, plus `network rm` returning `409` for such an attachment; removal of the network's own DNS helper; label/negative-label/`until` vectors matching container prune; invalid and unsupported filters, bodies and extra query parameters rejected before deletion; stable name order; per-network events; stop-on-failure reporting; and ownership-checked removal when a native network was replaced outside DockAir, for both prune and `network rm`.
- `NetworkPruneClientTests.swift` with `scripts/tests/fixtures/network-prune-client.mjs` runs the real Docker CLI against an explicit private Unix socket and private Docker configuration, checking `docker network prune` label, negative-label and `until` filters with retained controls, rejection of the unsupported `dangling` filter and idempotence, backed only by offline fixtures.
- Run the focused tests with `make test FILTER=NetworkPrune`; `make check` runs the full gate.
- Execution used offline fixtures only. No real network pruning, native VM/build workflow, service restart, remote CI or push was performed.

## Unused-volume prune (2026-10-21)

**Implemented:** `POST /volumes/prune` / `docker volume prune` removes DockAir-brokered volumes not referenced by any container record, under the mutation gate and through the ordinary volume removal path. With API 1.42+ and unversioned paths (1.45) the default selects only volumes labeled `com.docker.volume.anonymous`; `all=true` includes named volumes. API 1.41 prunes every unused volume, with an explicit `all=false` rejected as a conflict, following Moby's implicit `all=true` for that version. New unnamed volumes, from container mounts or `POST /volumes/create`, now carry the label; earlier anonymous volumes lack it and are retained by default. Filters are `label`, `label!` and `all` (Go ParseBool spellings, conflicting values `400`); label semantics match container prune. Other filters return `501` and bodies/other query parameters `400`, all before deletion. `SpaceReclaimed` is measured as allocated backing bytes before removal, with unreadable entries counted as zero. One `volume destroy` event is emitted per volume. Errors stop the batch (`volume prune stopped after N completed removals: ...`) without restoring earlier removals. Image, network and system prune remain unsupported; `docker system prune` can partially complete before failing at an unsupported endpoint. Version handling, `all` validation and the anonymous label were checked against pinned [Moby 26.1.0 volume routes](https://raw.githubusercontent.com/moby/moby/v26.1.0/api/server/router/volume/volume_routes.go) and [volume service](https://raw.githubusercontent.com/moby/moby/v26.1.0/volume/service/service.go), not executed against a live Moby engine. DockAir intentionally prunes its own `type=ext4` option volumes (Moby skips volumes with options), stops on the first removal failure and emits no aggregate `prune` event.

### Short regression evidence

- `VolumePruneTests.swift` covers the Moby label on container-created and unnamed API volumes; default anonymous-only selection on unversioned, 1.42 and 1.45 paths; `all` inclusion of named volumes; label/negative-label vectors matching container prune; invalid and unsupported filters rejected before deletion; the 1.41 implicit `all` conflict with an explicit `all=false`, extra query parameters and bodies; and retention of volumes referenced by stopped containers.
- `VolumePruneClientTests.swift` with `scripts/tests/fixtures/volume-prune-client.mjs` runs the real Docker CLI against an explicit private Unix socket and private Docker configuration, checking `docker volume prune` default, `--all` and label filter behavior with retained controls and idempotence, backed only by offline fixtures.
- Run the focused tests with `make test FILTER=VolumePrune`; `make check` runs the full gate.
- Execution used offline fixtures only. No real volume pruning, native VM/build workflow, service restart, remote CI or push was performed.

## Creation-age filters for container prune (2026-10-08)

**Implemented:** `POST /containers/prune` now accepts `until` alongside the existing label filters. It compares persisted creation time inclusively, not last exit/start time. Normal creation records currently store whole seconds; this feature does not reconstruct subsecond history. One cutoff is parsed before candidate selection or effects; relative durations are resolved once and floored to Unix seconds. Absolute timestamps retain separate integer seconds/nanoseconds, avoiding Double rounding at a destructive boundary. Bad or unsupported stored creation timestamps are retained when filtering by age.

The bounded parser accepts signed Go-style durations, nonnegative Unix timestamps and calendar dates in years 1970–9999. Zone-less calendar input uses the daemon's fixed offset at request time. Inputs are limited to 256 UTF-8 bytes, fractional components to nine digits, durations to Int64 nanoseconds and numeric timestamps to year 9999. Empty/inactive-only age groups, multiple distinct values and invalid dates fail with `400` before deletion; identical duplicate strings are de-duplicated. Negative durations and future dates are accepted deliberately. See `docs/COMPATIBILITY.md` for the exact supported subset. Parsing and creation-time semantics were checked against pinned [Moby 26.1.0 prune](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/prune.go) and [timestamp handling](https://raw.githubusercontent.com/moby/moby/v26.1.0/api/types/time/timestamp.go), not executed against a live Moby engine.

### Short regression evidence

- **Eight new Swift test functions**, including parameterized vectors, cover duration composition/sign/units and overflow, zero handling, epoch/calendar fractions, leap/invalid dates, explicit offsets, fixed local offset versus historical DST, the year-9999 boundary, oversized input, distinct/duplicate/empty filters and malformed values before any deletion. A relative one-nanosecond duration at an exact second boundary must select the preceding second.
- Route fixtures prove deletion before and exactly at the cutoff, retention one nanosecond afterward, label conjunction, retention of malformed creation metadata, and independence from a deliberately future `finishedAt`. Boolean-set inactive values are tested, as is ordinary removal without an age filter afterward.
- The real Docker CLI fixture now runs **three cases**: `1h`, RFC3339 and Unix-second cutoffs. Each removes an old eligible target while preserving recent, protected-label and running controls, checks idempotence, and rejects unsupported `status` filters before effects. It uses explicit private Unix sockets/configuration, **Docker CLI 29.8.2** and **Node 26.2.0**, backed only by `FixtureRuntime`.
- Final `make check`, with all native opt-ins removed, passes **39 JavaScript tests** (13.892 s), Node-only syntax checks, strict Swift formatting and **201 enabled Swift tests / 226 total / 25 native skips** (2.390 s, excluding 32.58 s compilation). All 25 tracked JavaScript files were parsed; no TypeScript was added.
- `make build` passes in **73.49 s**, refreshing only repository-local `bin/dockair` (**0.19.0 / API 1.45**). Production code was unchanged by the final additional test vectors. `git diff --check` and all **135 local Markdown link targets** pass.
- Bounded Sol 6.1 and Luna 6 read-only reviews reported no actionable blocker. Those reviews were static inspection, not independent test runs or native validation.

The existing non-forcing removal path, lifecycle/ownership guards, volume retention, partial-success behavior and unmeasured `SpaceReclaimed: 0` are unchanged. No real container pruning, native build/VM workflow, service restart, remote CI, push or long-run soak was performed in this slice. The initial prune entry below is historical: its `until` rejection has now been superseded.

## Quiescent container prune and removal-result retry (2026-10-08)

**Implemented:** `POST /containers/prune` / `docker container prune` selects managed, quiescent created/stopped/missing-native records and delegates to the existing non-forcing deletion path under the mutation gate. Running/transitional/unknown native states, active exit observers, pending restarts and mismatched ownership are skipped. All volumes are retained. The response reports committed IDs and an unmeasured `SpaceReclaimed: 0`. Errors stop the batch without undoing prior removals; cancellation does not begin another item after current cleanup returns.

Filters are limited to `label` and `label!`, in existing array/boolean-set encodings. Unsupported filters, including `until`, are rejected before effects. Positive conditions are conjunctive; a negative group excludes the conjunction of its active conditions, with an empty group selecting nothing. This follows the label-group implementation in [Moby 26.1.0 prune](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/prune.go) and [MatchKVList](https://raw.githubusercontent.com/moby/moby/v26.1.0/api/types/filters/parse.go), rather than the current CLI documentation's generic OR wording. This is an explicit API subset, not full prune equivalence. Image, volume and network pruning remain unsupported; a multi-endpoint `docker system prune` can complete its container step before failing elsewhere.

### Short regression evidence

- **14 new Swift test functions**, including parameterized route/filter/failure matrices and a real Docker CLI fixture, cover API 1.41–1.45/unversioned routing; idempotence; label existence/value and positive/negative groups; malformed/unsupported requests before deletion; created/exited/dead selection with running/transitional/pending/observer/foreign/untracked controls; named/anonymous volume retention; sequential partial failure and destroy events; failed-save retry and removed waiters; pending exec/scheduler cleanup; observed exit 17; and cancellation during a native-delete fixture that deliberately ignores cancellation until released.
- The first focused run exposed an incorrect test oracle: the fixture named `neither` still has `team=red`, so the key-only `label=team` condition must include it. Only that expected list was corrected; key/value matching logic was not weakened.
- `containerPruneDockerClient` uses **Docker CLI 29.8.2**, **Node 26.2.0**, an explicit private Unix socket and private Docker configuration. Unsupported mixed `until` filters preserve the candidate; CLI label/negative-label flags remove only the intended ID, retain controls and remain idempotent. Docker's `--force` bypasses its confirmation prompt; the fixture proves no native forced deletion occurs.
- Final `make check` passes **39 JavaScript tests** (13.838 s), Node syntax checks, strict Swift formatting and **193 enabled Swift tests / 218 total / 25 native skips** (2.388 s, excluding compilation). The new real-client fixture passes in **0.620 s**. All 25 tracked JavaScript files are parsed by the Node-only gate; no TypeScript source was introduced.
- `make build` passes in **75.27 s**, refreshing repository-local `bin/dockair` (**0.19.0 / API 1.45**) without installing or restarting a service. `git diff --check` and **135 local Markdown link targets** pass. No release or push was performed.
- An initial cold review identified the retry defect below. After its correction, a separate bounded read-only review found no remaining concrete blocker. These reviews are static evidence, not native validation.

### Removal-save retry RCA

**Symptom / root cause:** the shared deletion path successfully deleted a never-started native container, then a metadata save failed. It computed removal status only after that save, so a retry saw no native snapshot and lost the previously established zero status. The registered removed waiter stayed pending until retry, but then completed with an unknown code. Earlier assertions checked completion, not the status value.

**Reproduction:** strengthening `containerPruneFailedSaveRetainsMetadataAndWaiterUntilRetry` to require status zero failed with `waiter.removal.code == nil` before the fix. The fixture replaces `state.json` with a directory to force the real Store commit to fail after native deletion.

**Fix:** compute the known result before native deletion, retain it in `ExitObservations.pendingRemovalCodes` only after successful native deletion/already-absent handling, and notify removed waiters only after metadata commits. A retry uses the receipt only if the native resource is absent and no persisted/observed exit code is available. Any present native resource, a newly observed run, or completed retirement clears the temporary receipt.

**Validation / boundary:** the original failing assertion now passes. A replacement native run invalidates the old zero, an arbitrary missing-native record without a receipt remains unknown, an observed exit 17 is preserved, and new observation/retirement clear the receipt. It is in-memory, scoped to this gateway, and does not recover a result across a gateway restart or make native deletion and Store commit atomic. External native changes remain outside a cross-client transaction guarantee.

All execution in this slice used offline fixtures or repository-local builds. No real prune, native VM/build workflow, shared-builder change, service restart, remote CI or long-run soak was performed. Long-run work remains deferred.

## Digest-qualified native-local BuildKit inputs (2026-10-07)

**Implemented:** the Docker-driver image-source adapter now accepts native-local `repository@sha256:…` and `repository:tag@sha256:…` records when their explicit digest exactly equals the validated native root descriptor. It reuses the existing source-policy and read-only OCI reverse-session store. A digest-qualified record creates only the supplied pinned alias and canonical repository/digest alias, never a mutable tag or implicit `latest`. Mismatching index/manifest digests are skipped before descriptor authorization. Tagged aliases, native `buildReference` precedence, caller pull/custom-policy bypasses, nested frontend propagation, session limits and content bounds remain unchanged.

### Short regression evidence

- **Seven new Swift policy test functions** inspect actual emitted protobuf rules and regexes. They cover exact aliases, tag/digest deduplication in both orders, root binding, malformed references and descriptor limits, skipped-root nonauthorization, reference precedence, preservation of unknown fields, nested frontend behavior, caller bypasses, session collisions/isolation and revocation.
- The existing real HTTP/2 fixture matrix now runs **six modes × tagged/digest references = 12 cases**. It checks metadata discovery, exact ranged layer bytes, unauthorized/unknown content, bad ranges, and cleanup using `FixtureRuntime`; it does not run a native builder.
- **Baseline control:** at `71b4fbd`, the extended matrix failed all six new digest cases because Control.Solve contained no source-policy field (12); the tagged cases reported no issues. After the change, all 12 cases pass.
- Final `make check`, with native opt-ins removed, passes **39 JavaScript tests** (14.225 s), Node syntax checks, strict Swift formatting and **179 enabled Swift tests / 204 total / 25 native skips** (2.388 s, excluding compilation). The transport matrix passes in **0.690 s**. Runtime: **Node 26.2.0**; **24 JavaScript files**, no TypeScript source files.
- `make build` passes in **87.01 s**, refreshing only repository-local `bin/dockair`, still **0.19.0 / API 1.45**. `git diff --check` and **134 local Markdown link targets** pass. No release was published.
- A separate read-only review traced reference admission, policy rewriting, descriptor authorization and cleanup and found no actionable correctness finding. This was static review, not another test run.

No native Buildx validation of the new digest path, remote CI or long-run soak was performed. Existing native tagged-base evidence is not evidence for the added digest-only path. Bare image-ID sources and legacy builder-v2 REST builds remain outside this slice. The supplemental validation incident below prevents claiming that this entire work session left native services/cache untouched.

### Supplemental validation incident: wrong runtime executed scripts

**Summary / root cause:** an agent-side syntax-check loop used `process.execPath` inside a context tool whose JavaScript runner was Bun 1.4.2, incorrectly assuming it was Node. Bun accepted `--check` but executed the files. This was a validation-command error, not a DockAir feature-test failure. The repository entry points include real native workflows, so treating the runtime flag as a portable parse-only contract was unsafe.

**Observed effect and containment:** the loop reached `scripts/build-guest-init.mjs` and started `container build` for `dockair-vminit:0.42.0-io-0e5c9c706907` using a newly staged `.build/dockair-guest-init-OWU9kg` context. The tool timeout did not terminate its synchronous child process tree. The checker was paused before it could advance, its script/build children terminated, and the checker killed; subsequent process checks confirmed all three exited. No shared service or builder VM was stopped as cleanup.

**Audit boundary:** earlier entry points were reviewed without rerunning them. Most stop on missing workspace/mode/name/host arguments; the evidence module and standalone extension do not invoke their exported workflows. Compose-development and exec-stream can run without arguments and reach Docker CLI calls; the current default Docker context resolves to a nonexistent local Unix socket, and the tool environment had no Docker/DockAir overrides. This is corroborating state, not a captured transcript of those earlier calls or proof about every dependency import. Read-only native inspection showed the builder still running with its **2026-10-05T10:09:28Z** start identity, two CPUs and 2 GiB, and the inspected init-image creation metadata still dated October 5. Builder cache/download state was not audited or rolled back; it must be treated as potentially changed. The unintended attempt is **not** native validation of digest-local builds.

**Fix and validation:** `make check-syntax` now verifies genuine Node.js 26 before enumerating tracked `.js`/`.mjs`/`.cjs` files and invoking the selected Node binary's `--check`. It is a prerequisite of `make test-scripts`, hence also `make check`. A harmless console-only sentinel produced no execution output under Node's `--check` but printed under Bun, reproducing and distinguishing the failure. `make check-syntax NODE=/opt/homebrew/Cellar/bun/1.4.2/bin/bun` then failed with the runtime diagnostic **before** reaching file enumeration. The full gate was rerun successfully using explicit Node. This guard protects the repository gate; it does not make arbitrary external runtime commands safe. Future supplemental checks must select Node explicitly and bound child lifetimes rather than trusting the tool runner's executable or RPC cancellation.

## Existing-container restart-policy updates (2026-10-07)

**Implemented:** `POST /containers/{ref}/update` / `docker update --restart=…`, limited to restart policy. The handler uses the existing mutation gate, policy validator and atomic Store, requires an owned native resource, and never calls a native start/stop/recreate/resource-update operation. Empty policy names mean no-op. Successful changes preserve run identity, manual-stop state, retry count and backoff; only an already-pending retry can be canceled/reassessed. The handler saves before changing scheduler state or emitting `update`. It also prevents a delayed first reconciliation from treating the explicit update as a startup restart, without consuming other containers' startup policies.

The behavior was checked against [Moby 26.1.0 update handling](https://raw.githubusercontent.com/moby/moby/v26.1.0/daemon/update.go), [container configuration updates](https://raw.githubusercontent.com/moby/moby/v26.1.0/container/container_unix.go), and the [restart manager](https://raw.githubusercontent.com/moby/moby/v26.1.0/restartmanager/restartmanager.go). This is a policy-only subset, not a claim of complete Docker update/resource compatibility.

### Short regression evidence

- **16 new Swift test functions** (including parameterized matrices and one Node-driven real Docker CLI/HTTP case) cover canonical policy/inspection/persistence; names, IDs and versioned routes; no-ops; malformed/unsupported inputs; meaningful pointer zero/false fields; AutoRemove; missing/replaced ownership; failed-save atomicity and no success event; pending-retry cancellation; eligible deadline/backoff/count preservation; later observed exits and retry limits; manual stops; first-reconciliation isolation; and policy recovery from a copied durable snapshot under a new Store lock.
- A real HTTP `wait` client receives streaming response headers while a retry is pending, then finishes with the known exit code after policy `no` cancels the retry. This proves release of an already-registered waiter, rather than issuing a new wait after the update.
- The Docker CLI check uses **Docker 29.8.2**, **Node 26.2.0**, a private Unix socket and **FixtureRuntime**. It exercises all four policy names, retry counts, inspection, unchanged native identity/memory, unsupported mixed updates and raw pointer-field requests. It does not use a native VM.
- `make check` passes: **39 JavaScript tests** (13.815 s), strict Swift formatting and **172 enabled Swift tests / 197 total / 25 native skips** (2.159 s, excluding compilation). The new CLI case passes in **0.654 s**.
- `make build` passes in **76.85 s**, refreshing only repository-local `bin/dockair` (still **0.19.0 / API 1.45**, no release published). All **24 JavaScript files** pass syntax checks; there are no TypeScript source files. `git diff --check` and **134 local Markdown file targets** pass.
- A separate bounded read-only review traced the handler through Store, exit observation, reconciliation and supervision and found no remaining actionable correctness issue. That review was static evidence, not an additional test run.

### Experiment ledger: CLI flag normalization

1. The new client test first failed against baseline `e89aa86` at the unsupported update route (HTTP 501). This establishes that it exercises the added feature.
2. After implementing the handler, Swift policy cases passed, but the CLI rejection case reproducibly reported `Missing expected rejection` for `--pids-limit=0`.
3. An isolated HTTP request recorder disproved a handler-validation defect: Docker CLI 29.8.2 encoded `--pids-limit=0` as **`PidsLimit:null`**, whereas `--pids-limit=-1` encoded **`PidsLimit:-1`**. The memory option encoded **`Memory:536870912`** as expected. No real Docker daemon or guest was used for this capture.
4. The fixture now uses `--pids-limit=-1` to exercise a real CLI resource update and separately sends raw `PidsLimit:0`, `MemorySwappiness:0` and `OomKillDisable:false` over HTTP. Those explicit pointer values must return 501 without changing the policy. The production validation was not weakened. The original test mistake came from assuming a CLI zero flag and an explicit JSON zero were equivalent.

No native VM, live service, shared builder, editor profile, long-run soak, remote CI or publication was involved. CPU/memory/resource updates remain unsupported. Native ownership is a point-in-time observation, not a cross-client transaction against simultaneous Apple CLI changes. Long-run testing remains deferred until core features are near mature.

## JavaScript / Node.js 26 standardization (2026-10-07)

The user superseded the earlier TypeScript/Bun requirement: use Node.js 26 and choose one scripting language throughout. DockAir now uses **JavaScript** for all Node-side scripts and tests, keeping the existing `.mjs` tools and VS Code `.js` extension. All five TypeScript test/helper files have been converted to `.mjs`; there are no remaining repository-owned TypeScript source files. Swift production code and Swift Testing remain unchanged apart from launching the detached-exec client fixture with Node instead of Bun.

- `.nvmrc` selects **26**, and CI reads that file instead of installing Node 22 plus Bun. `make test-scripts` and the Dev Containers package's `npm test` use `node --test`. No npm dependencies were added.
- The shared test helper uses native Node test/after hooks with the existing 15-second per-test bound and LIFO resource cleanup. Helper subprocesses use `process.execPath`; no separate runtime resolver or Bun APIs remain.
- `make check` passed on **Node v26.2.0**: **39 JavaScript tests** (15.259 s), strict Swift formatting, **156 enabled Swift tests / 181 total / 25 native skips** (2.044 s, excluding compilation). The real Docker CLI / fixture HTTP detached-exec check passed under Node.
- `npm test --prefix examples/devcontainers` independently passed the same **39 tests**. All **23 repository-owned JavaScript files** passed `node --check`; the three regression suites retain their assertion lines and test declarations. No active Bun or obsolete TypeScript fixture references remain, and `git diff --check` passed.
- Disposable negative checks verified that both deliberate test failure and test timeout return nonzero and still run all registered cleanup hooks in LIFO order.

No native VM, long-run soak or remote CI run was performed for this runtime-only follow-up. Earlier verification entries below are historical; this section supersedes their runtime/setup instructions.

## Core-first continuation: detached exec and TypeScript/Bun tests (2026-10-07)

**Historical results for `e4f532e`; the JavaScript/Node.js 26 section above supersedes the runtime configuration in this entry.**

The recovery hardening below was committed as `cf014a9`. The user then deferred all-day/long-run testing until core features are near mature and selected TypeScript with Bun for test scripts. No long-run harness changes were integrated. The [next milestones](../README.md#next-milestones) now prioritize core compatibility and short deterministic checks.

### Detached execution

`POST /exec/{id}/start` with `Detach:true` now returns ordinary HTTP 200 after a positive native startup notification, without waiting for command completion or upgrading the connection. A shared gate-held helper avoids reacquiring the POST handler's mutation gate. Output is drained/discarded without a frame queue. Tracked tasks preserve running/exit inspection and events, and existing container-removal/gateway-shutdown paths cancel and drain them. Startup failure and a missing runtime startup notification return errors rather than false success. Detached stdin remains explicitly unsupported; detached TTY without stdin retains resizing. Native cancellation remains cooperative, and detached execs do not survive gateway shutdown.

The new Bun/TypeScript client check first failed against the old implementation with HTTP **501**, then passed against the change using the real Docker CLI and Unix HTTP server with a **fixture runtime**, not a native VM. It verifies ordinary response framing, acknowledgment before completion, duplicate rejection, exact exit status and `docker exec --detach`. Focused Swift cases additionally cover held/cancelled startup, ownership/stopped/removed/shutdown boundaries, startup failure, absent startup notification, 8 MiB output without a consumer, both output channels, TTY sizing, and removal/shutdown drainage. The initial resize assertion exposed a fixture lacking the resize protocol implementation; the corrected fixture now records and verifies `[32,100]` then `[40,120]`. An older compatibility test still expected detached status 501; it now expects 200 while retaining its assertion that the Dockerode `stdin` transport hint cannot enable guest stdin.

### Short verification gate

- All **39 offline regressions** are now `.test.ts` files executed by **Bun 1.4.2**. A typed per-test helper awaits cleanup and preserves both test and cleanup failures. The production reconnect/generator and retained legacy integration helpers are still invoked with the real Node executable; Bun is not silently substituted for their runtime.
- `make check` passes: **39 Bun tests**, strict Swift formatting, **156 enabled Swift tests / 181 total / 25 native skips**. Bun completed in **18.43 s** and Swift tests in **2.061 s**, excluding compilation. The Swift suite includes the Bun-driven real Docker client check when Bun and Docker are installed.
- `make build` passes in **74.01 s** and refreshes only the repository's `bin/dockair`; it reports **0.19.0 / Docker API 1.45**. No release was published or installed globally.
- `git diff --check` and **133 local Markdown file targets** pass. CI is configured for Bun 1.4.2 plus Node 22; that remote CI run has not been observed here.

No native VM or all-day soak was run for this slice. Native services, the shared builder and normal editor profiles were not changed. The existing low-memory accumulated-state failure remains unresolved and is not a prerequisite for the next core feature.

## Offline IDE recovery hardening (2026-10-07)

**Summary.** This continuation hardens the existing reconnect client and its evidence gate; it does **not** establish new live IDE reliability. Hung local inspections now obey their budget, cancellation reaps a signal-resistant Docker client, and known Docker global options before `inspect` retain recovery without overriding explicit endpoint selection. The final API verifier rejects incomplete or contradictory traces before running its existing native-identity and host/guest content checks.

### Root cause and fix

- `scripts/docker-reconnect.mjs` previously checked the retry deadline only after awaiting the child. A hung child never returned to that check; forwarding a signal once also left the wrapper waiting if the child ignored it. Each retried inspection now has a timer for the **remaining shared budget**. Timeout discards partial JSON and returns a diagnostic; cancellation forwards the original signal and escalates after 250 ms, then preserves the caller's signal. Ordinary exec is never replayed or given an execution-duration limit. The optional shorter-budget diagnostic setting is documented in [Dev Containers](DEVCONTAINERS.md#automated-api-recovery-check).
- Command detection assumed `inspect`/`exec` occupied the first argument. It now consumes known global option values before locating the command. Explicit long and attached short host/context overrides still opt out. Subprocess regressions also check generated-wrapper quoting, selected-endpoint isolation, permissions, failure propagation and refusal to overwrite unrelated files.
- `verify-ide-api.mjs` previously counted success records and tested individual end durations, without proving complete paired operations or a successful challenged round. Synthetic traces demonstrated acceptance of unmatched/duplicate operations, a missing challenged success, duplicate outage evidence, negative durations, invalid timestamps, stale completion and success evidence removed into another run. `ide-api-evidence.mjs` now validates producer ordering, complete contiguous rounds, unique starts/ends/save states, finite bounded timing, recent round cadence/completion, and distinct outage-to-success relationships. The real Docker identity/content checks and separation from manual editor flags remain in the caller.

The prior CI gate ran Swift checks only. `make check` now includes all offline Node tests, with Node 22 configured in CI; `make test` remains Swift-only and `make test-scripts` is the standalone offline gate. No npm dependency installation is needed for these tests.

### Experiment ledger and validation

| Experiment | Result and boundary |
| --- | --- |
| Archived original helper with three new focused regressions | **0/3 passed**: hung inspection exceeded the shortened budget, signal-resistant child blocked cancellation, and a global-option-prefixed inspection failed instead of retrying. Each watchdog cleaned its disposable processes. |
| Independent default-budget control, with no timeout override | Original helper still waited at **32,010 ms** and required the watchdog. Updated helper returned status 1 at **30,043 ms**, with the timeout diagnostic and no partial stdout. Both used deliberately hung fake Docker clients, not native containers. |
| Original API verifier against 17 producer-shaped synthetic cases | **9 passed / 8 failed assertions**: the eight malformed cases above were incorrectly accepted. The healthy trace and existing rejection/identity controls passed. |
| Updated offline suite | **39/39 passed**: 14 reconnect, 5 generated-wrapper and 20 verifier tests. Verifier tests execute the real checker against disposable manifests/files plus an explicitly fake Docker client, including retained identity and host/guest mismatch rejection. |
| Retained real success-log replay, `dockair-ide-fqZniZ` | Pure validation accepts **37 document / 37 filesystem rounds**, two outages, **917,632 ms**. This reuses the October 6 log; it neither launches Code nor rechecks today's guest. |
| Retained failed-log replay, `dockair-ide-Pn7P2d` | Rejected because the API probe recorded a failure. The earlier accumulated-state failure is not reclassified as a success. |
| Combined local gate | `make check` passes on Node **26.2.0**: **39 Node tests**, strict Swift formatting, **140 enabled Swift tests / 165 total / 25 native skips**. Swift tests took **2.008 s**. Node 22 CI execution has not been observed in this session. |

No native VM, Apple service, shared builder or ordinary Code profile was changed. No fresh fifteen-minute/all-day soak was run. Repeated-client and accumulated-state low-memory reliability remain unresolved; this change makes future recovery evidence stricter rather than claiming that workload fixed.

## IDE inspection recovery and 512 MiB follow-up (2026-10-06)

The continuation resumes the remaining IDE-recovery task. Docker CLI **29.8.2**, Dev Containers **0.469.0** and the selected `dockair-vminit:0.42.0-io-0e5c9c706907` guest are used. Times in this record are UTC.

### Failure path and scoped client fix

A real `docker inspect --type container` against an absent private socket exits 1 and prints `[]` plus a Unix connection error. Installed Dev Containers source catches every inspection exception in `di`, returns no container, then throws `Container no longer exists` from authority resolution. The October 5 renderer log records that exact terminal error while independent inspection proved the native guest survived. A gateway restart necessarily closes its exec tunnels; absence of the socket is a transport failure, not evidence of guest removal.

The [reconnect helper](../scripts/docker-reconnect.mjs) retries only inspection failures identifying the selected Unix endpoint with ENOENT/ECONNREFUSED. It buffers failed-attempt output, preserves actual missing-container/API errors, and stops retrying after a 30-second budget or cancellation. Exec waits for socket availability before its first launch and is never replayed. Explicit host/context overrides, remote endpoints and other commands retain ordinary Docker behavior. Its generated fixture wrapper pins Node/Docker paths. The IDE session now records the selected init image for later private-gateway startup; cleanup can reopen that recorded store after an earlier runner already stopped it. No gateway, native service, shared builder, global Docker context or ordinary Code profile is reconfigured.

| Experiment | Result and limit |
| --- | --- |
| Initial 512 MiB API baseline, 06:58:16.357–07:13:19.357 | **37 document and 37 filesystem rounds**, no slow warnings/errors, maximum operation **497.399 ms**. Supported-API evidence only. |
| Inspection-only eight-second outage at 07:37:44 | Ordinary inspection failed in **21.970 ms**; retry inspection recovered in **8,317.578 ms**; genuine missing container failed in **48.727 ms**. Code management and extension-host WebSockets reconnected automatically. A separate helper shell launched during the gap and failed; inspection alone did not certify full recovery. |
| First exec-preflight replay | Failed before certification: scanning all arguments mistook the guest `sh -c` for a Docker context override. Parsing now stops at the Docker target and consumes known Docker option values. The regression includes `exec -u root TARGET sh -c …`. |
| Corrected exec preflight at 07:55:42 | Eight-second outage recovered inspection in **8,136.062 ms**, the guest write ran exactly once, and a real missing container failed in **41.316 ms**. |
| Same-guest client relaunch, 07:58:43.740–08:13:47.642 | **37 document and 37 filesystem rounds**, no slow warnings/errors, maximum **736.114 ms**; one live eight-second outage passed, followed by clean saves in the same client run. Not a two-outage certification. |
| Further same-guest client relaunch at 08:33:46 | Filesystem round 2 took **193,694.567 ms**, document save **189,703.901 ms**, and its document was closed. The delays began before planned outages. Later read/write calls were canceled when the isolated client was closed at **08:41:41.114**. This is a failed responsiveness run, even though some bytes eventually arrived. |
| Guest snapshot during that failure | Three surviving Code server/agent/pty generations, **85,924 KiB MemAvailable**, no swap. Retained processes/resource pressure are a candidate, not a proven cause; no memory-exhaustion diagnosis is claimed. |
| Outage scheduling gap exposed by that failed run | Two native inspection/exec controls passed, but an overdue save schedule had collapsed to zero delay. They do not certify fresh IDE recovery. The scheduler now refuses stale rounds; the final verifier requires two distinct rounds and an API call actually waiting across each outage. |
| Strict harness repair | Each API operation has a 30-second deadline, closed documents fail immediately, and old logs with longer operations cannot pass the final check. The runner waits for each challenged save before scheduling another outage. |
| Final reconnect regressions | All **six Node tests** pass in **3.023 s**, including output/error isolation, no mutation retries, binary exec/exit status, socket preflight, and inspection/exec cancellation. The first socket-listener test was blocked by the sandbox; its permitted rerun passes. |
| Existing Swift baseline | Strict formatting and **140 enabled tests / 165 total / 25 native skips** passed in **2.023 s**. The continuation changes client/test helpers and documentation; no Swift runtime code was changed in this session. |

The failed fixture was owner-scoped cleaned, with its profile, manifest and logs retained in `/private/tmp/dockair-ide-Pn7P2d`. The fresh strict fixture at `/private/tmp/dockair-ide-fqZniZ` passed **08:51:05.710–09:06:23.342 UTC**, **917.632 seconds**, with **37 document saves and 37 filesystem rounds**. Two eight-second outages challenged fresh rounds **26 and 27**; a document-open call and a document-save call actually waited across the gaps. Code recovered automatically in the same client run, every document remained open/clean, and final host/guest contents matched. The **512 MiB / one-CPU** guest retained native start **08:50:55.876 UTC**. Maximum operation time was **8,394.814 ms**; outside intervals overlapping the planned outages it was **1,766.931 ms**. All four five-second warnings belonged to the two deliberate outages; no API error occurred. `apiProbeResults` records this API result without setting manual editor flags. The client, container, generated image tag and private gateway were cleaned; its resource store is empty and socket absent. Native inventory contains only the pre-existing builder, whose creation/start remain **2026-10-05T10:09:24/10:09:28Z**. The generated `bin/docker-ide` wrapper passes shell syntax and real Docker version forwarding; its generator provides the ordinary-endpoint Code setting without changing app preferences. The [repeatable workflow](DEVCONTAINERS.md#automated-api-recovery-check) keeps API results separate from manual editor-ready flags. A passing fresh-guest control cannot erase the failed accumulated-state replay, establish all-day reliability or justify killing other users server processes.


The follow-up cleanup audit found that `docker rm --volumes` had retained each fixture's named `vscode` volume. The cleanup helper now explicitly removes named volumes through the recorded private gateway. Repeating cleanup on both fixtures passed. The final audit reads the actual persisted `Containers`, `Networks` and `Volumes` fields and confirms all are empty, both volume directories are empty, sockets and generated image tags are absent, and no fixture client, gateway or replay process remains. The shared builder still has its original creation/start times; profiles, manifests and logs remain available for diagnosis.

## Guest I/O deadlock investigation (2026-10-05)

A disposable diagnostic runtime omitted the PID namespace only for `dockair-guest-io-debug-1005`, exposing that VM's `vminitd` through `/proc/1`. All host I/O changes from the rejected candidates were reverted. The test's main process independently recorded kernel stacks to `/private/tmp/dockair-guest-io-debug/guest-stacks.log`; it did not depend on exec output remaining responsive.

At **09:03:30 UTC**, a native 5 MiB duplex transfer timed out after **215,268 bytes**. Guest-init thread **109**, previously waiting in epoll on descriptor **10**, was blocked in `anon_pipe_write`, syscall `write(29, …, 4096)`. Descriptor 29 was blocking (`flags: 01`) and pointed to **pipe:[139]**. The transfer's `cat` process **417** read stdin from that same pipe and was itself blocked in `anon_pipe_write` to stdout **pipe:[141]**. The guest-init epoll set contained the read end of pipe 141 (descriptor 31). Killing only the identified test `cat` returned thread 109 to `do_epoll_wait`. This establishes the circular wait in the shared guest I/O relay, explaining why moving host writes off Swift's cooperative executor did not resolve it. The diagnostic namespace change is not a production fix and is never installed globally.

Source tracing matches the capture: `Epoll.add` makes only the registered reader nonblocking; `IOPair` writes synchronously to the unregistered, blocking destination on the single `ProcessSupervisor` event thread. The [upstream patch](../scripts/patches/containerization-0.42.0-io-backpressure.patch) registers a duplicate destination descriptor for nonblocking writable events, preserves a single page of pending bytes, resumes both ends after backpressure, and yields after 64 pump iterations. Duplicating the descriptor avoids colliding with a terminal's other relay subscription. EOF/close drains pending bytes asynchronously; interrupted syscalls retry. Host stdin/output changes from earlier rejected candidates are absent.

The candidate and an unchanged negative control were compiled with Swift **6.3.3** in an isolated Linux VM from Containerization **0.42.0**, revision `c0185aea5c04fcd4d1cfe9359e0066a380835403`. Both use the same glibc/library packaging. The first candidate image panicked in the dynamic loader because the stock pre-procfs executable placeholder is relative. An absolute `/proc/self/exe -> /sbin/vminitd` placeholder fixes packaging; the failed boot and a premature test against the unstarted guest are not counted as relay tests. A chroot loader check reached the expected mount-permission boundary, then the corrected image booted normally.

| Experiment | Result |
| --- | --- |
| Matched unpatched guest | Empty EOF passed; first 5 MiB round trip stalled after **2,197,372 bytes**, killed at **20 s**. |
| Patched native guest | Five 5 MiB rounds and **twelve concurrent 50 MiB transfers** passed exact length/hash; each concurrent transfer took **430–576 ms**. |
| Backpressure and stream lifecycle | Paused stdout, delayed stdin consumption, 20 MiB stderr duplex, empty EOF, nonzero exit, and TTY output passed. Unrelated exec while stdout was paused completed in **79 ms**. Killing the identified blocked-reader test process completed in **68 ms**, returned 137, and subsequent exec remained responsive. |
| DockAir selected init image | `DOCKAIR_INIT_IMAGE` selects the image for newly created guests, including the native API's explicit `initImage` argument. Five Docker 5 MiB rounds passed in **453–579 ms**. The original native system default is unchanged. |
| Live IDE plus concurrent transfers | Fresh `/private/tmp/dockair-ide-AVpN7D`, 2 GiB, timer flag confirmed in launch arguments. Twelve mixed Docker/native 50 MiB transfers with 3.5-second paused readers passed while the API save probe continued. |
| Full IDE API soak | **09:30:51.344–09:45:53.748 UTC**, **37 document save/read-back rounds**, no five-second warnings/errors, maximum measured operation **412.077 ms**. This is supported-API evidence, not a new manual editor-ready/reconnect certification. The isolated client/guest/image/gateway were cleaned afterward. |
| Local checks | Strict formatting and **139 enabled tests / 164 total / 25 native skips** passed in **2.085 s**. |

The first validated image used manifest `sha256:173e9b6042c47dec3775170fd686451c4d16d6a5f9e1e49d1f32ab3f35c3dcac`. The repository Dockerfile rebuild subsequently completed successfully and now supplies `dockair-vminit:0.42.0-io-0e5c9c706907`: index `sha256:60b91be356576de39e3cb50894cbadf1c47a41c0a3693fc715810f16035cc4ff`, manifest `sha256:094ccc2932f80d11accb86b592aa7237b05ea5fe9a112444e031226cdb027624`. Both final saved stress commands (`--stress` and `--native --stress`) passed against that rebuilt image, including five sequential 5 MiB transfers, twelve concurrent 50 MiB transfers, empty EOF, backpressure, delayed stdin, stderr, exit status, TTY and cancellation. Cancellation of the identified backpressured process completed in **65.631 ms through Docker** and **47.501 ms natively**, followed by a responsive exec. An initial short-tag launch exposed upstream default-reference normalization behavior; DockAir now normalizes the selected reference before configuring it. The short-tag replay and both final stress runs pass. The [rebuild helper](../scripts/build-guest-init.mjs) pins the upstream checkout and base-image digests, applies the saved patch, and tags by patch hash. It now preserves existing builder resources, SSH and managed color environment settings.

### Separate host-network failure during validation

New test VMs had `eth0` administratively up but **NO-CARRIER**, zero received packets and dropped outbound packets, before the guest patch was used. Restarting the disposable build VM did not restore the link. Its dependencies were fetched through a temporary Unix-socket proxy restricted to Ubuntu/GitHub hosts. NAT and host-only network-plugin startup both returned **VMNET_FAILURE (1001)**. The first diagnostic network job repeatedly exited with code 1 and held the API's network-create lock while its client awaited status. That owned job was booted out; restarting only the native API cleared the request queue but did not cure vmnet creation. A deprecated entitlement-inspection command gave a misleading warning; supported signature/entitlement checks passed, so no signing change was made.

The native matrix was stopped while network creation remained stuck. Archive/copy, volumes, automatic removal, delayed exit observation, cancellation, interactive exec, supervision and gateway recovery cases passed; automatic HTTP publication failed. Build/Dev Containers/Testcontainers opt-in cases were skipped in that invocation. It is **not a full passing matrix**. The normal native image-build command subsequently recreated the shared builder at **09:40:35 UTC** because its managed environment added `NO_COLOR=true`; CPU/memory stayed 2 CPUs/2 GiB. Its previous cache may need rebuilding. The new builder also lacked connectivity, so the repository image rebuild was canceled during dependency fetching. The helper was corrected to preserve those settings; no cache-prune command was issued. At that point broad daily-development readiness remained blocked by host networking, separately from the validated guest I/O fix.

Recovery then stopped the native services at **09:57:53 UTC** and started them at **09:58:08 UTC**, after the owned test guests were removed and the shared builder was stopped. Restarting the same builder restored carrier and an external Ubuntu HTTP fetch; creating and deleting a fresh native network also passed. No Mac reboot, VPN change, image deletion or cache prune was required. The corrected image-build helper retained the builder identity (creation **09:40:35 UTC**, restart **09:58:41 UTC**) throughout the successful rebuild. The earlier CLI-triggered builder replacement and possible cache loss remain recorded above.

### Shared builder configuration discovered by the recovered matrix

The first recovered, fully enabled native matrix passed **26/28 cases in 135.855 s**. Networking, automatic ports, Compose, registry Dev Containers and Testcontainers recovered. The classic Docker build recreated the shared builder at **10:09:24 UTC** with `NO_COLOR` removed; its start changed to **10:09:28 UTC**. A concurrent remote Buildx request failed its h2c upgrade with 500, and the UID workflow selected the unsupported docker-container driver while the builder was unavailable. These failures are not guest-relay regressions and are not counted as passing coverage.

Apple Container's `BuilderStart` compares resources, managed color environment, image and SSH configuration on every classic build. DockAir's classic build now retains the observed builder CPU/memory, `NO_COLOR`, `BUILDKIT_COLORS` and SSH mode; missing required SSH-agent configuration fails before launching the CLI. A regression covers conflicting inherited color settings, 4 GiB/4 CPU preservation and missing-agent rejection. The native classic-build scenario now checks both builder creation and start timestamps across the build. Concurrent external builder reconfiguration is outside this guarantee.

The next matrix, with deliberately conflicting `NO_COLOR=1`, passed **27/28 in 135.885 s**. Builder creation/start remained **10:09:24/10:09:28 UTC**, the classic-build identity assertion passed, and the UID-derived image workflow passed. The sole failure was an owned Buildx proof container's unforced removal receiving the documented five-second teardown `503`. Its test now retries only that exact transient response with a 30-second deadline; other failures still propagate, and the production teardown limit is unchanged. Strict local checks after the builder fix passed **140 enabled / 165 total / 25 native skips in 2.011 s**.

### Final supported-workflow result

The final fully enabled concurrent matrix passed **all 28 native cases in 143.521 s**, with `NO_COLOR=1` deliberately differing from the shared builder. Buildx sessions passed in **118.050 s**, UID-derived images in **122.948 s**, and service DNS/Compose in **143.521 s**. Builder creation/start stayed **10:09:24/10:09:28 UTC**. Both final saved guest-stream stress modes passed against the repository-built image. Strict Swift formatting, JavaScript syntax, `git diff --check` and **116 local Markdown link targets** passed. The final release build completed and `bin/dockair version` reports **0.19.0 / Docker API 1.45**. The test gateway was stopped; native inventory contains only the running shared builder and the built-in default network. The isolated IDE window was already closed; the user's ordinary Code window was not modified.

This supports daily use of the documented development workflows **with the selected patched guest and the covered-window timer workaround**. It does not establish full Docker parity, all-day/low-memory IDE stability, or automatic recovery across the earlier gateway-inspect race. Existing guests need recreation to acquire the patched init image. Earlier builder replacements may have discarded build cache; the final runs preserve the current builder.

## Follow-up IDE reproduction (2026-10-05)

The user requested completion of the remaining intermittent IDE failure after the bounded passing runs below. A fresh 2 GiB fixture was prepared at `/private/tmp/dockair-ide-0xL0bQ`. A disposable local extension measures VS Code's supported `workspace.fs` write/read calls separately from `WorkspaceEdit` plus `TextDocument.save`, then verifies exact read-back contents. It writes dedicated probe files in the remote test workspace and records operation durations and a local extension-host heartbeat. These are automated API checks, not manual editor-ready checkpoints.

The initial extension-development launch restored a local folder and produced only `file`-scheme activation events; it provides no remote evidence. Loading the same probe only into the isolated extension directory and opening the known Dev Container URI through the official Code launcher produced `vscode-remote` activation at **07:44:25.323 UTC**. Thirty-six document rounds passed, then round 37 failed immediately with `Document has been closed`: the probe retained an unopened document past Code's cached-model lifetime. Reopening on each round fixes that probe defect. Reusing a restored document then produced an immediate `File Modified Since` error; a unique document filename per run removes that setup conflict. Neither probe error is counted as the original save stall.

The corrected probe independently reproduced failures. Evidence remains in `/private/tmp/dockair-ide-0xL0bQ`; timestamps below are UTC. No automated API result is counted as a manual editor-ready checkpoint.

| Control | Result |
| --- | --- |
| Gateway restart at 07:57 | Dev Containers attempted `docker inspect` while the private socket was absent, reported `Container no longer exists`, and abandoned management reconnection. Inspection afterward confirmed the same running guest and original start time **07:36:53.143**. Reopening the client restored saving. |
| Ordinary launch at 08:00:02 | Eighteen document/filesystem rounds passed; both calls in round 19 stalled during a 5 MiB exec transfer. They were canceled after about **486 seconds** by a client reload. The user confirmed that reload was manual; it is not automatic recovery. |
| Second large-transfer intervention | Saving stalled again. At **08:11:46.768**, only the identified test `cat` process was killed. Both pending operations completed at **08:11:46.877**, after about **57 seconds**, in the same extension-host run. Later minute-spaced delays still occurred, so this intervention does not explain every IDE symptom. |
| First timer-flag API control | `--disable-background-timer-throttling` reached the actual renderer. **28 document rounds over 332 seconds** passed; longest operation **455 ms**, with one-minute idle intervals after the first two minutes. Window coverage for this first control is unconfirmed. |
| User-confirmed covered ordinary replay | Same guest/profile, flag removed, activation **08:31:27.033**. Round 27 delayed `workspace.fs.writeFile` by **37.196 s** and `TextDocument.save` by **35.650 s**. Earlier rounds passed. |
| Covered timer-flag replay | Same guest/profile, flag restored and confirmed on renderer PID 89448. Activation **08:38:01.389**, stopped **08:45:57.939**: **29 document rounds and 30 filesystem rounds over 476.550 s**, no five-second warnings, maximum operation **3.366 s**. Each loop uses five-second spacing initially, then one-minute gaps. This supports a bounded covered-window workaround; it does not certify indefinite use, manual UI readiness, or native stream reliability. |

Large duplex transfers also expose a native-runtime issue independently of VS Code. The saved `examples/devcontainers/verify-exec-stream.mjs` runs five exact 5 MiB round trips in one owned guest and always removes that guest after a timeout. Plain Alpine and the Feature image each passed a single Docker transfer, and a five-round Docker control passed. A five-round direct native control passed three rounds, then stalled on round four after **1,345,036 bytes**. Other clean-guest Docker and native controls also stalled. This is intermittent, not an image-specific or universally failing operation. Initial harness setup used a reserved label and was rejected before creating a guest; the saved harness uses a permitted ownership label.

Stack samples located blocked writes in the native `LinuxProcess.startStdinRelay`, while fresh small DockAir execs still completed in **47 ms**. Isolated upstream candidates were built under `/private/tmp/dockair-runtime-stdin-fix` and selected only for uniquely named disposable guests by pre-registering their individual launchd services. The installed runtime and shared builder were unchanged. Moving stdin writes onto Dispatch passed ten sequential 5 MiB transfers; an otherwise identical build without that change failed its first transfer after **3,907,584 bytes**. However, the candidate failed four concurrent 50 MiB transfers, so it was rejected as an adequate fix. Replacing the native output readiness callbacks with dedicated POSIX read loops alone also failed that concurrent check; combining both changes failed too. These failed controls remain evidence; none of the candidates is recommended for installation. The guest `vminitd` source also dispatches I/O callbacks on a shared supervisor thread, which warrants investigation, but no guest-side deadlock cause has been validated. A `/proc/1` check inside the container observed the container's PID namespace, not `vminitd`, and supplies no guest-init stack evidence.

The isolated client was closed and all additional candidate/control guests were removed. Ordinary helper cleanup removes the IDE guest, generated image and private gateway while retaining logs, profiles and probe data. No candidate patch is included in the production source or installed runtime. The saved reproducer and optional `DOCKAIR_IDE_TIMER_CONTROL=1` helper setting pass JavaScript syntax checks; `git diff --check` and all **111 local Markdown link targets** checked in the root README and documentation pass. Earlier Swift/native suite results below remain historical coverage, not proof that the newly reproduced stream issue is resolved.

## Development compatibility investigation (2026-10-05)

The current working tree adds Docker container rename and a read-only native image source for Docker-driver Buildx. Rename preserves the native identity and guest hostname; creating a replacement with the old Docker name allocates a separate native identity. The native `nativeBuildKitSessions` regression now derives an image from a freshly loaded local-only base, checks its inherited environment and 160 KiB file, and verifies that a same-named Dockerfile stage still executes. The focused source-policy/content run took **15.439 seconds**. A clean full native matrix subsequently passed all **26 cases in 110.426 seconds**, including Docker/Buildx, Compose recreation, Dev Containers and Testcontainers. A fresh large Ubuntu base also completed a cold download and local-output proof. A later ordinary-launch 2 GiB IDE replay passes the editor-ready ten-minute recovery soak; earlier intermittent IDE failures and an earlier concurrent build-stream failure are retained below.

The experiment ledger records failures as well as passing controls:

| Experiment | Result and implication |
| --- | --- |
| Baseline strict local check | 134 enabled tests passed; 23 opt-in native skips. |
| Full concurrent native matrix | Compose attempted a rename during recreation and received `501`; BuildKit and supervision also failed under combined load. These failures remain in the ledger rather than being erased by narrower passing runs. |
| Rename fixture before/after implementation | Missing route reproduced `501`; two focused tests pass with preserved native identity, old-name reuse, ownership checks and failed-persistence rollback. |
| Three native Compose suites after rename | DNS, multiple networks and supervision initially passed in **39.718 s**; the later replay including forced recreation passed in **68.130 s**. |
| Fresh Python 3.13.9 slim cold-build control | Registry download and local proof output passed. This smaller image does not disprove the previously observed larger-image failures. |
| Existing UID boundary harness | Published-base UID rewrite passed; forced CLI and modern Buildx local-base resolution failed as documented. |
| Initial OCI source adapter | Local-base lookup still used the registry. Tracing identified modern Buildx's empty Control frontend and nested LLBBridge calls carrying `buildkit-controlapi-buildid`. |
| HTTP/2 range regression | A 170,000-byte read reproduced `RST_STREAM CANCEL`. Waiting for stream closure after the final frame allows buffered DATA to drain; six range/authorization/error cases then passed. AsyncChannel writes acknowledge enqueueing rather than completed HTTP/2 delivery. |
| LLDB attempt | The breakpoint resolved in `BuildKitImages.rewriteFrontend`, but macOS denied debugger attachment. Source tracing and disposable instrumentation supplied the remaining evidence. |
| Exact-policy conversion | Wildcard and exact-selector DENY controls produced the expected policy error, proving the builder received and matched the policy. BuildKit's EXACT formatter keeps the source identifier during CONVERT, explaining continued registry resolution. |
| Literal wildcard conversion | The shared BuildKit **0.26.2** process crashed with `fatal error: concurrent map writes` in `sourcepolicy.(*wildcardCache).Match`. The builder was restored with its existing disk/cache; its start timestamp consequently changed. The adapter switched to escaped, anchored REGEX selectors to avoid that mutable cache. |
| Anchored regex conversion | OCI resolution reached the reverse session, but the content RPC header used `oci:dockair-native-…`; handling its namespace removed `unknown service containerd.services.content.v1.Content`. The complete native Buildx regression then passed. |
| Worker metadata-cache control | A worker that already cached the manifest requested a layer directly and was denied by the initial root-only graph. Preloading reachable index/manifest metadata before forwarding authorizes that layer without depending on another ancestor fetch. |
| Large content and bandwidth-probe fixture | Exact 1,700,000-byte range, session/store/digest isolation, invalid ranges, finished-session revocation and 300 PINGs pass. Content is read in chunks of at most 64 KiB; bounded control-frame allowance is 16,384 per 30 seconds. |
| Positive CLI UID replay | The published base, forced CLI Linux-host branch with its local-only base, home ownership, Feature execution and non-root host-workspace write pass. The paired Buildx/UID run passed in **27.092 s**. |
| Fresh Ubuntu cold build | `mcr.microsoft.com/devcontainers/base:ubuntu-24.04` downloaded **155.71 MB, 74.30 MB, 28.86 MB and 13.46 MB** layers through Docker-driver Buildx and returned the exact local-output proof. Shared cache was retained afterward. |
| First full matrix after the image adapter | **24/26 passed in 108.173 s**; Docker-driver Buildx and published UID setup received HTTP/2 `CANCEL` resets. This remains an intermittent failure, not an established resource-pressure diagnosis. |
| Instrumented concurrent replays | All 26 native cases passed in **117.709 s** and **111.263 s**. A SwiftNIO window-update error appeared in passing requests too; a standalone window-refill test also passed, so that error alone is insufficient to explain the resets. |
| Concurrent proxy drain negative control | Sixteen RPCs with paused readers and 1.7 MiB responses failed with `CANCEL` in **1.542 s** when the downstream stream-drain wait was removed. Restoring it passed in **1.638 s**. The smaller 200 KiB control passed even without the wait and was strengthened rather than treated as proof. |
| Clean concurrent native replay | All **26 native cases passed in 110.426 s** with diagnostics removed. Local-base derivation succeeds; explicit `--pull` fails against the local-only tag in the registry as expected. Three passing matrix runs do not erase the earlier intermittent failure. |
| Final strict local check | Strict formatting and **139 enabled tests** pass (**162 total, 23 opt-in native skips**) in **2.128 s**, including the concurrent RPC regression. The first final check stopped at indentation in the new pull test; formatting fixed it before tests ran. |
| Release executable | `bin/dockair version` reports **0.19.0**, Docker API **1.45**. |
| Two direct Swift invocations | Command Line Tools lacked the Testing macro plugin. Neither invocation ran the integration; rerunning through the repository's Xcode configuration fixed the toolchain error. `make test-native FILTER=…` now honors the requested filter. |

Native content access is scoped to the active session and descriptors reachable from its image roots. Only content Info/Read methods are served, reads use at most 64 KiB per chunk, and finishing a build revokes its descriptor graph. Source policies use literal anchored references, preserve explicit pull mode and an existing Control source policy, and leave Dockerfile stage names intact. The protocol fixture verifies fields added by callers survive adaptation and unrelated build IDs receive no policy. Temporary deny/trace probes were removed.

The [Compose development application](../examples/compose-development/README.md) adds a built Python HTTP service and PostgreSQL 17.6 with an ext4 volume. The private release-gateway replay verifies automatic loopback publication, service DNS, a committed database increment, host bind edits, app force recreation and database persistence after both services are removed and recreated. Its dependency-free Node verifier is also covered by `nativeComposeDevelopment`.

| Additional experiment | Result and implication |
| --- | --- |
| First application write and repeated reproduction | POST returned 503, but a direct SQL increment returned 2, proving the first write committed. `psql` appended `UPDATE 1` to the numeric output; the example's integer conversion failed. `--quiet` suppresses command tags; writes remain single-attempt. |
| Corrected release-gateway application replay | Build, health, DNS, published HTTP, host edits, app force recreation and database persistence passed; the unique project, data volume and app image were removed. |
| First native invocation | Missing `DOCKAIR_TEST_BUILD=1` skipped the test; it supplied no native evidence. |
| Enabled native application replay | Failed in **7.693 s** because the app initialized before `db` DNS converged. The existing DNS contract publishes records asynchronously. Bounded idempotent initialization retries address this fixture startup race. |
| Native application with bounded initialization | Passed in **30.337 s**, including exact data, new app/database IDs and persistence; gateway containers, volumes and networks were empty after cleanup. |
| First Compose Dev Containers CLI replay | Failed in **1.309 s** before gateway build execution: Compose 5.6.0's Bake client denied reading the CLI-generated Dockerfile outside its context. |
| Compose CLI generated files inside the owned context | Passed in **16.155 s** with CLI 0.89.0: application/database startup, guest HTTP, `/app` and remote environment, lifecycle markers, guest-to-host write, reuse and restart. `TMPDIR` is scoped to child processes inside the temporary workspace; ordinary Bake entitlement checks remain enabled. |
| Strict local check after both scenarios | **139 enabled tests** passed, **164 total / 25 native skips**, in **1.985 s** excluding compilation. |
| Expanded concurrent native matrix | All **28 cases** passed in **162.313 s**; Compose development took **127.862 s**, Compose Dev Containers **109.720 s**, Buildx **135.191 s** and UID **139.124 s**. Two transient DNS helper-readiness errors recovered before their suites passed. No build `CANCEL` failure occurred. Cleanup left only the shared builder and current isolated IDE guest. |

The new Compose CLI configuration uses root, disables UID updating and environment probing, and retains the application command. It does not certify arbitrary Compose configurations or GUI recovery. The [Compose 5.6.0 source](https://github.com/docker/compose/blob/v5.6.0/pkg/compose/build_bake.go) and [Bake filesystem entitlement reference](https://docs.docker.com/reference/cli/docker/buildx/bake/#allow-extra-privileged-entitlement---allow) explain the client-side generated-file boundary. No wildcard filesystem grant or shared client reconfiguration was added.

A fresh protocol-3 IDE fixture at **2 GiB / one CPU** was prepared in `/private/tmp/dockair-ide-cqanLf` using the release gateway. The computer tool could read the local test window but returned `noWindowsAvailable`, invalid accessibility elements and a ScreenCaptureKit capture error for input attempts; its screenshot and accessibility text also disagreed. The user confirmed that the visible window responds normally. No remote-editor save checkpoint or soak has been counted from this attempt, and these tool failures do not establish a gateway/IDE runtime failure. The earlier pending-save evidence above remains unresolved.

On the next goal continuation, the same fixture still had no editor checkpoints. Selecting the exact test window through Code's Window menu did not restore keyboard input. Closing the disposable window reported `noWindowsAvailable` but changed the observed workspace to an empty app window; its recorded isolated profile/workspace was then reopened through the official Code launcher. A fresh **Reopen in Container** notification appeared, but its input attempt returned an invalid accessibility element. Independent bounded Docker controls before and after this window replay verified a running guest with the original start time, no `.vscode-server` process and zero checkpoints at **00:18:44 UTC on October 5**. That attempt had not attached. No proof file was synthesized.

Keyboard input subsequently recovered in the same isolated window. **Reopen in Container** attached to the existing guest, and its integrated terminal produced the Feature/architecture proof. Every subsequent proof edit used the remote editor. Protocol 3's initial, repeat, normal **Developer: Reload Window**, gateway reconnect and settled checkpoints passed, each with an observed completed save. The guest retained its original **2026-10-04T23:36:57.429Z** native start time.

| IDE checkpoint | UTC, October 5 | Result |
| --- | --- | --- |
| Initial editor save | 00:23:34.712 | Exact host/guest contents and editor-ready observation passed. |
| Repeat after idle | 00:25:30.893 | Passed on the same native run. |
| Normal window reload | 00:29:22.468 | Passed after the window reattached. |
| Private gateway restart | 00:29:26.972 | Guest remained running. |
| Reconnect save | 00:30:11.750 | Passed after Code's reload prompt. |
| Settled save | 00:31:30.990 | Passed after more than 60 seconds. |
| Baseline verification | 00:31:34.211 | All five stages passed; this flag was subsequently cleared by the soak failure. |

The soak began at **00:31:38.576 UTC**. Five spaced fresh saves passed at **00:33:12.622**, **00:34:17.267**, **00:36:01.515**, **00:37:56.440** and **00:39:56.408**. Additional private gateways restarted after rounds two and four, at **00:34:20.759** and **00:38:00.056**; Code reloaded and reattached after each. The sixth challenge was issued at **00:40:00.622** and edited after the ten-minute threshold, but it remained dirty with **Writing into file...**, initially absent from the host file. `editor-failed` recorded stage `soak-6` and cleared completion flags. No successful soak verification is claimed.

During this final save stall, gateway exec returned the expected output in **0.050 s** and direct Apple Container exec in **0.086 s**. Both reported approximately **1,082,000 KiB MemAvailable**. Renderer logs recorded `onWillSaveTextDocument` timeouts and recurring remote extension-host unresponsive/responsive transitions. The guest contained four surviving Code server trees from the reconnects. These observations do not establish memory exhaustion or a native-exec deadlock.

Node debugger inspection reached the current extension host **7182**, Code server **7098**, and tunnel processes **7111 / 7132**. Their sampled socket queues were empty and reads active; the tunnel byte counters matched the connected server's counters. An initial attempt to close the debugger with a dynamic import did not release its listener, so subsequent requests still targeted PID 7182 and supplied no evidence for the other processes. The corrected control used Node's built-in module accessor, checked each actual PID and closed its debugger. The save eventually reached disk and the UI cleared, while the repeated responsiveness pauses remain recorded. Late delivery does not certify the requested stable soak or identify a transport fix.

Further controls in the same fixture narrowed the failure:

| Live diagnostic | Result and implication |
| --- | --- |
| Two gateway and one native persistent echo controls | Each passed fourteen fresh small writes separated by five seconds. After startup, replies took approximately **0.7–1.9 ms**. No general idle-period exec stall was reproduced. |
| Fresh remote-editor Save As | A separate diagnostic file remained in the remote Save As progress state, then eventually saved. The main proof was not replaced or synthesized. |
| Guest Code thread wait sites | The current server and extension host were waiting in epoll/futex calls; no sampled thread was waiting on a filesystem request. |
| Gateway LLDB and host samples | Attachment to the validated current private gateway **73133** succeeded; it detached normally afterward. Threads included ordinary pipe reads and event-loop waits. The local Dev Containers extension host **73147** and gateway were also sampled. This does not retroactively supply a stack for the earlier denied/stale debugger attempts. |
| Management protocol inspection | WebSocket incoming buffer length **0**, no flow-manager read/write queue, and only **2** outgoing messages awaiting acknowledgement. The filesystem provider had no held resource lock or open write handle. |
| Bounded filesystem method trace | The second GUI diagnostic edit was issued at **01:09:21.652 UTC**. The traced `stat` arrived at **01:10:26.208** and completed in **2 ms**; `writeFile` arrived at **01:11:26.208** and completed in **6 ms**. The trace recorded only method names/times, and its original channel was restored before cleanup. The delay preceded filesystem execution. |

The repeated minute-aligned recovery makes client background scheduling a candidate for a separate control, not an established cause. [Electron's visibility documentation](https://www.electronjs.org/docs/latest/api/browser-window) includes macOS window occlusion, and [Chromium's timer documentation](https://developer.chrome.com/blog/timer-throttling-in-chrome-88) describes minute-batched hidden-page timers. The installed Code `mainImpl.js` sets `backgroundThrottling: false` for Sessions windows, while the tested ordinary workbench uses its normal defaults. An isolated client launch disabling only background timer throttling is the next differential; no gateway workaround or global Code preference has been added.

The isolated window was closed and normal owner-scoped cleanup removed its guest, generated image and private gateway. The shared builder/cache remain. Its proof, manifest, bounded echo controls, debugger state and host samples remain under `/private/tmp/dockair-ide-cqanLf`.

A new **2 GiB / one CPU** fixture at `/private/tmp/dockair-ide-Kxywlw` was launched with only `--disable-background-timer-throttling` added to the ordinary isolated Code arguments. Its manifest records the experimental arguments; process inspection confirmed the flag reached the remote workbench renderer. The user confirmed that the earlier window was mostly covered. Initial automation again encountered `noWindowsAvailable`, invalid elements and capture failure, so those input attempts supply no timer-control result. After the user brought the new window forward, guest terminal execution and all five protocol-3 editor-ready stages passed. The foreground hold was released before the settled check, allowing the user to resume other applications. Foreground placement is an additional changed condition: these checks alone cannot attribute improvement to the launch flag. The timer-control soak passed: **six spaced fresh saves over 643.354 seconds**, with private gateway restarts after rounds two and four. Every save cleared in the editor and passed exact host/guest contents and unchanged-run checks. `soak.verifiedAt` is **2026-10-05T01:40:18.884Z**. The timer-control manifest and proof are preserved as `session-timer-control.json` and `timer-control-proof.txt`; the canonical manifest now begins a same-profile control with the timer flag removed. Window occlusion during the successful soak has not yet been confirmed, so neither a timer root cause nor ordinary-launch stability is claimed. The guest retained native start time **2026-10-05T01:14:13.235Z**.

| Timer-control checkpoint | UTC, October 5 | Result |
| --- | --- | --- |
| initial | 01:24:30.358 | Editor-ready exact-content check passed. |
| repeat | 01:26:04.987 | Editor-ready exact-content check passed. |
| reload | 01:26:51.782 | Editor-ready exact-content check passed. |
| reconnect | 01:27:41.180 | Editor-ready exact-content check passed. |
| settled | 01:29:25.389 | Editor-ready exact-content check passed. |

The same-profile ordinary-launch comparison has passed all five editor-ready stages with fresh random challenges. Real renderer inspection confirmed the timer flag is absent. An initial process scan included its own inspection command and incorrectly reported flagged processes; that scan was discarded before any checkpoint. The ordinary-launch soak also passed: **six spaced fresh editor-ready saves over 641.700 seconds**, with gateway restarts after rounds two and four. A transient fifth-save dirty marker cleared before verification; no checkpoint was counted while it was pending. The same container ID and original native start time were retained. Its completed manifest/proof are archived as `session-default-completed.json` and `default-control-proof.txt`. The timer flag is therefore unnecessary for this passing setup; occlusion is unconfirmed and the earlier failing runs remain unexplained. This establishes bounded 2 GiB recovery coverage, not indefinite/background or 512 MiB IDE reliability.

The completed isolated client was closed and owner-scoped cleanup removed its guest, image tags and private gateway. Both control manifests/proofs and renderer diagnostics remain under `/private/tmp/dockair-ide-Kxywlw`; the shared builder/cache were preserved.

Node syntax, Python compilation without writing bytecode, configuration JSON and whitespace checks passed. All **115** local documentation targets in the repository-owned guides/examples exist. The first link-check invocation also traversed installed dependencies and reported their unpublished relative links; the scoped rerun excluded `node_modules`. The two new development scenarios do not reset Apple's shared builder, delete its cache or change Docker's selected context.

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

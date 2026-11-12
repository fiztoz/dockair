#!/usr/bin/env node
// Build-free Compose Watch verification.
//
// The fixture starts an already cached image with no build and no pull, keeps
// its bootstrap app on a read-only bind mount outside every watched path, and
// lets Compose Watch sync content and configuration into the guest filesystem.
// The app reports Linux inotify events, its cached content snapshot and a boot
// token, so this script can prove real kernel events rather than per-request
// polling.
//
// Usage: the native gateway fixture invokes this script with no arguments and
// provides DOCKAIR_VERIFY_ROOT=<private temp dir>, DOCKER_HOST=unix://<root>/docker.sock,
// DOCKER_CONFIG=<root>/docker-config and TMPDIR=<root>/tmp. The verifier mints
// its own project name and refuses any other docker daemon or context.

import assert from "node:assert/strict";
import { existsSync, mkdirSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import {
  abortError,
  assertDockairStatus,
  cleanupArgs,
  composeArgs,
  copyExample,
  createWorkdir,
  delay,
  describeEnvironment,
  describeExit,
  fail,
  httpJson,
  inheritedEnv,
  parsePort,
  removeControlFiles,
  removeWorkdir,
  requestGatewayRestart,
  runDocker,
  safeReason,
  spawnWatch,
  terminateWatch,
  uniqueProject,
  validateVerifyRoot,
  waitFor,
} from "./verify-lib.mjs";

const source = dirname(fileURLToPath(import.meta.url));

// Guest paths are constants, never derived from host input or from the fixture
// description. The service runs as user 1000:1000 and owns these directories.
const GUEST_CONTENT = "/tmp/app";
const GUEST_CONFIG = "/tmp/config/config.json";

// Bounded teardown budgets. Teardown owns a separate, never-aborted signal so a
// SIGINT during the pipeline cannot leave the project or the workdir behind.
const TEARDOWN_TIMEOUT_MS = 180_000;
const TEARDOWN_BUDGET_MS = 240_000;
const PS_TIMEOUT_MS = 60_000;
// The native fixture answers the test-only control handshake; keep both the ack
// wait and the reconnection wait finite and well inside its process timeout.
const RECOVERY_TIMEOUT_MS = 90_000;
const RECOVERY_SETTLE_MS = 60_000;

if (process.argv.length > 2) {
  console.error("[compose-watch] refusing positional arguments; this verifier mints its own project name");
  process.exitCode = 2;
} else {
  await main();
}

async function main() {
  const lifecycle = new AbortController();
  const signal = lifecycle.signal;
  const project = uniqueProject();
  const env = inheritedEnv();

  let stage = "fixture";
  let fixture;
  let workdir;
  let file;
  let contentDir;
  let configFile;
  let watch;
  let watchExit;
  let base;
  let cleaned = false;
  // The current text of the renamed top-level demo file; the recovery stage may
  // edit it again, and the later restart must preserve whatever it holds.
  let renamedText = "compose-watch-atomic\n";

  // A signal handler only aborts. Every active operation observes the same
  // signal, and exactly one `finally` performs the teardown.
  for (const name of ["SIGINT", "SIGTERM"]) {
    process.once(name, () => {
      if (signal.aborted) return;
      console.error(`[compose-watch] ${name} during ${stage}: aborting, then tearing down only this project`);
      process.exitCode = 128 + (name === "SIGINT" ? 2 : 15);
      lifecycle.abort(name);
    });
  }

  /** Start a pipeline stage; never start one after an abort. */
  function enter(name) {
    if (signal.aborted) throw abortError(signal);
    stage = name;
  }

  async function compose(args, options = {}) {
    const result = await runDocker(composeArgs(project, file, args), {
      cwd: workdir,
      env,
      timeoutMs: options.timeoutMs ?? 240_000,
      signal,
    });
    if (result.code !== 0) throw fail(stage, `docker compose ${args[0]} failed (${describeExit(result)})`);
    return result.stdout.trim();
  }

  async function endpoint() {
    if (!base) base = `http://127.0.0.1:${parsePort(await compose(["port", "app", "8090"], { timeoutMs: 60_000 }))}`;
    return base;
  }

  function read() {
    return endpoint().then(url => httpJson(`${url}/`, { signal }));
  }

  async function containerId() {
    const id = await compose(["ps", "-q", "app"], { timeoutMs: 60_000 });
    assert.match(id, /^[0-9a-f]{12,64}$/u, "unexpected container id");
    return id;
  }

  async function startedAt(id) {
    const result = await runDocker(["inspect", "--format", "{{.State.StartedAt}}", id], { env, timeoutMs: 30_000, signal });
    assert.equal(result.code, 0, `docker inspect failed (${describeExit(result)})`);
    const value = result.stdout.trim();
    assert.ok(value.length > 0, "container inspect returned no StartedAt");
    return value;
  }

  function guest(command, options = {}) {
    return compose(["exec", "-T", "app", ...command], { timeoutMs: 60_000, ...options });
  }

  /**
   * Run one guest shell command without failing on a non-zero exit. Used for
   * existence probes, where "absent" is the expected answer. Every script passed
   * here is a verifier-authored literal.
   */
  async function guestProbe(script) {
    const result = await runDocker(composeArgs(project, file, ["exec", "-T", "app", "sh", "-c", script]), {
      cwd: workdir,
      env,
      timeoutMs: 60_000,
      signal,
    });
    if (result.code !== 0) throw fail(stage, `guest probe failed (${describeExit(result)})`);
    return result.stdout.trim();
  }

  /**
   * Guest file read. Nested paths are verified this way on purpose: the example
   * app arms exactly one non-recursive inotify watch on the content root, so a
   * nested change must be read from the guest filesystem instead of being
   * inferred from an event counter that would never move.
   */
  async function guestText(path) {
    const result = await runDocker(composeArgs(project, file, ["exec", "-T", "app", "cat", path]), {
      cwd: workdir,
      env,
      timeoutMs: 60_000,
      signal,
    });
    return result.code === 0 ? result.stdout : null;
  }

  /** Guest-visible byte size, or null when the path does not exist. */
  async function guestSize(path) {
    const answer = await guestProbe(`if [ -e ${path} ]; then stat -c %s ${path}; else echo absent; fi`);
    if (answer === "absent") return null;
    assert.match(answer, /^[0-9]{1,12}$/u, `guest stat of ${path} did not report a size`);
    return Number(answer);
  }

  async function guestFiles() {
    return guest(["ls", "-A", GUEST_CONTENT]).catch(() => "unavailable");
  }

  /**
   * Wait until the guest reports the same boot token twice in a row. Compose
   * Watch's `initial_sync` may restart the container once (the configuration
   * rule is `sync+restart`), so a restart caused by the initial sync must never
   * be counted as the configured edit's restart.
   */
  async function stableState({ timeoutMs = 120_000, intervalMs = 1_000, label = "a stable guest state" } = {}) {
    let previous;
    let stable = 0;
    let last;
    await waitFor(
      async () => {
        const state = await read();
        last = state;
        stable = previous !== undefined && state.boot === previous ? stable + 1 : 0;
        previous = state.boot;
        return stable >= 1;
      },
      { timeoutMs, intervalMs, signal, label },
    );
    return last;
  }

  function contentKeys(state) {
    return Object.keys(state.content).sort().join(",");
  }

  /** Bounded, signal-free teardown of only this project and this workdir. */
  async function cleanup() {
    if (cleaned) return;
    cleaned = true;
    const problems = [];
    const teardown = new AbortController();
    const budget = setTimeout(() => teardown.abort("teardown budget"), TEARDOWN_BUDGET_MS);
    try {
      if (watch) {
        try {
          const exit = await terminateWatch(watch.child, { graceMs: 10_000, killGraceMs: 10_000 });
          console.error(
            `[compose-watch] reaped the owned watch process (exit code=${exit.code ?? "none"} signal=${exit.signal ?? "none"} escalated=${exit.escalated})`,
          );
        } catch (error) {
          problems.push(error);
        }
      }
      if (workdir && file) {
        try {
          const down = await runDocker(cleanupArgs(project, file), {
            cwd: workdir,
            env,
            timeoutMs: TEARDOWN_TIMEOUT_MS,
            signal: teardown.signal,
          });
          if (down.code !== 0) problems.push(fail("teardown", `compose down failed (${describeExit(down)})`));
        } catch (error) {
          problems.push(error);
        }
        try {
          const remaining = await runDocker(composeArgs(project, file, ["ps", "-a", "-q"]), {
            cwd: workdir,
            env,
            timeoutMs: PS_TIMEOUT_MS,
            signal: teardown.signal,
          });
          if (remaining.code !== 0) {
            problems.push(fail("teardown", `compose ps cleanup verification failed (${describeExit(remaining)})`));
          } else if (remaining.stdout.trim().length > 0) {
            problems.push(fail("teardown", "the owned project still has containers"));
          }
        } catch (error) {
          problems.push(error);
        }
      }
      if (workdir) {
        try {
          removeWorkdir(workdir, fixture?.tmp);
        } catch (error) {
          problems.push(error);
        }
      }
      if (fixture) {
        // Only the two fixed handshake file names this verifier wrote; nothing
        // else in the fixture root is ever touched.
        try {
          removeControlFiles(fixture);
        } catch (error) {
          problems.push(error);
        }
      }
    } finally {
      clearTimeout(budget);
    }
    for (const problem of problems) console.error(`[compose-watch] cleanup failed: ${safeReason(problem)}`);
    if (problems.length > 0 && process.exitCode === undefined) process.exitCode = 1;
  }

  try {
    // Fixture gate: prove the private root matches its socket, its docker
    // configuration, its temp directory and its state directory, and that the
    // daemon behind that socket reports this exact state directory, before any
    // docker command can touch anything.
    enter("fixture");
    fixture = validateVerifyRoot(env);
    await assertDockairStatus(fixture, { signal });
    if (signal.aborted) throw abortError(signal);

    enter("workdir");
    workdir = createWorkdir(fixture.tmp);
    file = join(workdir, "compose.yaml");
    contentDir = join(workdir, "watch", "content");
    configFile = join(workdir, "watch", "config", "config.json");
    copyExample(source, workdir);

    // Client-side schema validation only; no daemon work and no image access.
    enter("config");
    await compose(["config", "--quiet"], { timeoutMs: 60_000 });

    enter("up");
    await compose(["up", "-d", "--wait", "--wait-timeout", "120"]);

    enter("boot");
    const boot = await read();
    assert.equal(boot.inotify, true, "the app must hold a kernel inotify watch on the content target");
    assert.equal(boot.recursive, false, "the example app must report a single non-recursive watch");
    assert.equal(boot.watchRoot, GUEST_CONTENT, "the app must watch exactly the synced content target");
    assert.equal(boot.events, 0, "no content event may be reported before Compose Watch runs");
    assert.deepEqual(boot.content, {}, "watched content must not be a host bind mount: the guest directory starts empty");
    assert.equal(boot.config.present, false, "configuration must arrive through Compose Watch, not through the image or a bind mount");

    enter("watch");
    watch = spawnWatch(composeArgs(project, file, ["watch", "--no-up"]), { cwd: workdir, env });
    if (!(await watch.spawned)) throw fail("watch", "the owned watch process failed to start");
    const onWatchClose = (code, exitSignal) => {
      if (cleaned || signal.aborted) return;
      // Fail fast instead of waiting out a sync timeout: an owned watch process
      // that exits early can never deliver the next edit. Only static exit
      // metadata is reported; captured child output is never printed or probed.
      watchExit = { code: code ?? null, signal: exitSignal ?? null };
      console.error(
        `[compose-watch] the owned watch process exited before verification completed (exit code=${watchExit.code ?? "none"} signal=${watchExit.signal ?? "none"})`,
      );
      lifecycle.abort("owned watch exited");
    };
    watch.child.once("close", onWatchClose);
    // A child that exited before the listener was attached must still abort now
    // rather than let the next stage wait for its full timeout.
    if (watch.child.exitCode !== null || watch.child.signalCode !== null) {
      onWatchClose(watch.child.exitCode, watch.child.signalCode);
      if (!signal.aborted) throw fail("watch", "the owned watch process exited immediately");
    }

    enter("initial sync");
    await waitFor(async () => contentKeys(await read()) === "message.txt,notes.txt", {
      timeoutMs: 90_000,
      signal,
      label: "initial content sync into the guest (message.txt, notes.txt only)",
    });
    // Settle the state first: `initial_sync` on the `sync+restart` rule may
    // restart the container once, and that restart is not the edit's restart.
    const settled = await stableState({ label: "a stable initial synced state" });
    assert.equal(settled.content["message.txt"].text, "compose-watch-v1\n");
    assert.equal(settled.content["notes.txt"].text, "notes-v1\n");
    assert.equal(settled.inotify, true);
    assert.ok(!("local.ignored" in settled.content), "ignored file must never be synced");
    assert.ok(existsSync(join(contentDir, "local.ignored")), "the ignored fixture file must exist on the host");
    assert.match(await guest(["cat", GUEST_CONFIG]), /"revision":\s*1/u, "initial sync must place configuration in the guest");
    assert.doesNotMatch(await guestFiles(), /local\.ignored/u, "ignored file must not exist in the guest");
    const baseline = await read();

    enter("content edit");
    const id0 = await containerId();
    const started0 = await startedAt(id0);
    const beforeEdit = baseline.events;
    writeFileSync(join(contentDir, "message.txt"), "compose-watch-edit\n");
    await waitFor(async () => (await read()).content["message.txt"]?.text === "compose-watch-edit\n", {
      timeoutMs: 60_000,
      signal,
      label: "edited content to reach the guest through inotify",
    });
    const edited = await read();
    assert.ok(edited.events > beforeEdit, `inotify event counter must increase (${beforeEdit} -> ${edited.events})`);
    assert.equal(edited.boot, baseline.boot, "content sync must not restart the application");
    assert.deepEqual(edited.config, baseline.config, "content sync must not reload boot-time configuration");
    assert.equal(await containerId(), id0, "content sync must keep the same container");
    assert.equal(await startedAt(id0), started0, "content sync must keep the same container start time");

    enter("atomic editor save");
    // Editors often write a temporary file and rename it over the original.
    // Ignore the temporary path but require the replacement event to sync.
    const atomicSave = join(contentDir, "editor-save.ignored");
    writeFileSync(atomicSave, renamedText);
    renameSync(atomicSave, join(contentDir, "message.txt"));
    await waitFor(async () => (await read()).content["message.txt"]?.text === renamedText, {
      timeoutMs: 60_000,
      signal,
      label: "an atomic editor-style replacement to reach the guest",
    });
    assert.equal((await read()).boot, baseline.boot, "an atomic save must not restart the app");
    assert.equal(await containerId(), id0);

    enter("create propagation");
    writeFileSync(join(contentDir, "created.txt"), "created-v1\n");
    await waitFor(async () => (await read()).content["created.txt"]?.text === "created-v1\n", {
      timeoutMs: 60_000,
      signal,
      label: "host create to propagate into the guest",
    });

    enter("delete propagation");
    unlinkSync(join(contentDir, "notes.txt"));
    try {
      await waitFor(async () => !("notes.txt" in (await read()).content), {
        timeoutMs: 60_000,
        signal,
        label: "host delete to propagate into the guest",
      });
    } catch (error) {
      const state = await read().catch(() => null);
      throw fail(
        "delete propagation",
        `${safeReason(error)}; guest content keys are ${state === null ? "unavailable" : contentKeys(state)}`,
      );
    }

    enter("rename propagation");
    renameSync(join(contentDir, "message.txt"), join(contentDir, "renamed.txt"));
    await waitFor(
      async () => {
        const state = await read();
        return state.content["renamed.txt"]?.text === renamedText && !("message.txt" in state.content);
      },
      { timeoutMs: 60_000, signal, label: "host rename to propagate into the guest" },
    );

    enter("ignored after watch");
    writeFileSync(join(contentDir, "added.ignored"), "must-not-sync\n");
    await delay(3_000, signal);
    const quiet = await read();
    assert.ok(!("added.ignored" in quiet.content), "a new ignored file must never be synced");
    assert.doesNotMatch(await guestFiles(), /added\.ignored/u, "a new ignored file must never reach the guest");

    enter("nested directories");
    // Nested paths are proven by reading the guest filesystem, never by the
    // event counter: the example app arms exactly one non-recursive inotify
    // watch on the content root, so a nested change raises no event there. The
    // sync itself is still required to carry nested edits, creates, renames and
    // deletes into the guest.
    const nestedFile = () => `${GUEST_CONTENT}/nested/inner.txt`;
    const nestedRenamed = () => `${GUEST_CONTENT}/nested/renamed.txt`;
    const nestedDeep = () => `${GUEST_CONTENT}/nested/deeper/deep.txt`;
    const nestedOwner = await guest(["stat", "-c", "%u:%g", `${GUEST_CONTENT}/nested`]);
    assert.equal(nestedOwner, "1000:1000", "initial nested directory must be writable by the configured service user");
    assert.equal(await guestText(nestedFile()), "nested-v1\n", "initial sync must copy files inside nested directories");
    assert.equal(await guestSize(nestedFile()), 10, "the nested file must arrive as a 10 byte regular file");
    assert.ok(!("nested" in baseline.content), "the cached snapshot only lists regular files in the watched root");
    const beforeNested = await read();

    writeFileSync(join(contentDir, "nested", "inner.txt"), "nested-v2\n");
    await waitFor(async () => (await guestText(nestedFile())) === "nested-v2\n", {
      timeoutMs: 60_000,
      signal,
      label: "a nested file edit to reach the guest",
    });
    assert.equal(await guestSize(nestedFile()), 10, "the nested edit must keep a 10 byte regular file");
    assert.equal((await read()).boot, beforeNested.boot, "a nested sync must not restart the application");

    mkdirSync(join(contentDir, "nested", "deeper"), { recursive: true });
    writeFileSync(join(contentDir, "nested", "deeper", "deep.txt"), "nested-deep\n");
    await waitFor(async () => (await guestText(nestedDeep())) === "nested-deep\n", {
      timeoutMs: 60_000,
      signal,
      label: "a newly created nested directory and file to reach the guest",
    });

    renameSync(join(contentDir, "nested", "inner.txt"), join(contentDir, "nested", "renamed.txt"));
    await waitFor(
      async () => (await guestText(nestedRenamed())) === "nested-v2\n" && (await guestSize(nestedFile())) === null,
      { timeoutMs: 60_000, signal, label: "a nested rename to propagate into the guest" },
    );

    unlinkSync(join(contentDir, "nested", "deeper", "deep.txt"));
    await waitFor(async () => (await guestSize(nestedDeep())) === null, {
      timeoutMs: 60_000,
      signal,
      label: "a nested delete to propagate into the guest",
    });

    enter("flat watcher");
    // The single watch stays flat. A write inside a nested directory that the
    // guest itself owns must not be reported, while the top-level guest write
    // below must be, which is what makes the event counter honest evidence.
    const beforeNestedWrite = await read();
    await guestProbe(`printf 'nested-guest\\n' > ${GUEST_CONTENT}/nested-demo/guest.txt`);
    assert.equal(await guestText(`${GUEST_CONTENT}/nested-demo/guest.txt`), "nested-guest\n", "the guest write must land");
    await delay(2_000, signal);
    const afterNestedWrite = await read();
    assert.equal(
      afterNestedWrite.events,
      beforeNestedWrite.events,
      "the example watcher is not recursive: a guest write inside a nested directory must not raise a root event",
    );
    assert.ok(!("nested-demo" in afterNestedWrite.content), "nested directories never appear in the cached snapshot");

    enter("guest-only event");
    const beforeGuest = await read();
    await guest(["sh", "-c", `printf 'guest-event\\n' > ${GUEST_CONTENT}/guest.txt`]);
    await waitFor(async () => (await read()).content["guest.txt"]?.text === "guest-event\n", {
      timeoutMs: 30_000,
      signal,
      label: "guest-side write to be reported by a kernel inotify event",
    });
    const guestState = await read();
    assert.ok(guestState.events > beforeGuest.events, "a guest-side write must raise the inotify event counter");
    assert.equal(guestState.boot, beforeGuest.boot, "a guest-side write must not restart the application");

    if (fixture.restartSupported) {
      enter("gateway recovery");
      // DockAir publishes no production control endpoint, so recovery is proven
      // through a test-only file handshake inside this private fixture root: the
      // verifier writes a correlated identifier, and the native fixture replaces
      // only its own GatewayServer on the same socket and Store, then acks that
      // identifier. The guest VM and the owned watch process are not touched.
      const idBeforeRecovery = await containerId();
      const beforeRecovery = await stableState({
        timeoutMs: RECOVERY_SETTLE_MS,
        intervalMs: 500,
        label: "a settled state before the private gateway restart",
      });
      const recovery = await requestGatewayRestart(fixture, { timeoutMs: RECOVERY_TIMEOUT_MS, signal });
      assert.equal(recovery.ready, true, "the fixture must acknowledge that its private gateway is ready again");
      assert.equal(watchExit, undefined, "replacing the private gateway must not end the owned watch process");

      // The socket was recreated, so resolve the published port again instead of
      // reusing a cached address, then require the ordinary Docker API to answer.
      base = undefined;
      const afterRecovery = await stableState({
        timeoutMs: RECOVERY_SETTLE_MS,
        intervalMs: 500,
        label: "the guest to answer through the replaced private gateway",
      });
      assert.equal(afterRecovery.boot, beforeRecovery.boot, "a gateway restart must not restart the guest process");
      assert.equal(afterRecovery.pid, beforeRecovery.pid, "the same guest process must still be running");
      assert.equal(await containerId(), idBeforeRecovery, "the container identity must survive a gateway restart");
      assert.equal(
        await compose(["ps", "-q", "app"], { timeoutMs: 60_000 }),
        idBeforeRecovery,
        "compose ps must still list the same container",
      );
      assert.match(await guestText(GUEST_CONFIG), /"revision":\s*1/u, "compose exec must still reach the guest");

      // The same owned watch process must still deliver host edits.
      const beforeRecoveryEdit = await read();
      writeFileSync(join(contentDir, "renamed.txt"), "compose-watch-recovery\n");
      await waitFor(
        async () => {
          const state = await read();
          return state.content["renamed.txt"]?.text === "compose-watch-recovery\n" && state.events > beforeRecoveryEdit.events;
        },
        { timeoutMs: 90_000, signal, label: "a host edit to reach the guest after the private gateway restart" },
      );
      const recovered = await read();
      assert.equal(recovered.boot, beforeRecovery.boot, "a post-recovery content edit must not restart the application");
      assert.equal(await containerId(), idBeforeRecovery, "a post-recovery content edit must keep the container");
      renamedText = "compose-watch-recovery\n";
      console.log(
        `compose-watch-recovery-ok: project ${project}: the private gateway was replaced while the owned watch process stayed alive; container identity, boot token and inotify delivery preserved`,
      );
    } else {
      console.error(
        "[compose-watch] the fixture does not declare restartSupported; the private gateway recovery stage is skipped (offline mocks only)",
      );
    }

    enter("config sync+restart");
    // Measure only the restart caused by this edit: settle first, then change
    // the configuration file and observe the new boot token and start time.
    const beforeRestart = await stableState({ timeoutMs: 60_000, intervalMs: 500, label: "a settled state before the configuration edit" });
    const idBefore = await containerId();
    const startedBefore = await startedAt(idBefore);
    writeFileSync(configFile, `${JSON.stringify({ revision: 2, mode: "sync-and-restart" }, null, 2)}\n`);
    base = undefined;
    await waitFor(
      async () => {
        const state = await read().catch(() => null);
        return state !== null && state.boot !== beforeRestart.boot;
      },
      { timeoutMs: 120_000, signal, label: "sync+restart to reboot the application with new configuration" },
    );
    const restarted = await read();
    assert.notEqual(restarted.boot, beforeRestart.boot, "sync+restart must produce a new boot token");
    assert.equal(await containerId(), idBefore, "sync+restart must reuse the same container");
    assert.notEqual(await startedAt(idBefore), startedBefore, "sync+restart must produce a new container start time");
    assert.equal(restarted.config.present, true, "reloaded configuration must be read at boot");
    assert.equal(restarted.config.value?.revision, 2, "the restarted process must load the current configuration");
    assert.equal(restarted.inotify, true, "the restarted process must re-establish its inotify watch");
    assert.equal(restarted.content["renamed.txt"]?.text, renamedText, "synced content must survive a restart");
    assert.equal(restarted.content["guest.txt"]?.text, "guest-event\n");

    enter("configuration is boot-time only");
    await guest(["sh", "-c", `printf '{"revision": 99, "mode": "guest-write"}\\n' > ${GUEST_CONFIG}`]);
    assert.match(await guest(["cat", GUEST_CONFIG]), /99/u, "the guest-side configuration write must land");
    const cached = await read();
    assert.equal(cached.config.value?.revision, 2, "configuration is cached at boot and must not be re-read per request");
    assert.equal(cached.boot, restarted.boot, "a guest-side configuration write must not restart the application");

    console.log(
      `compose-watch-ok: build-free image, project ${project}: initial sync, inotify content edit, create/delete/rename, ignore rules, nested sync via guest reads, a flat (non-recursive) demo watcher and sync+restart configuration`,
    );
  } catch (error) {
    if (signal.aborted) {
      console.error(`[compose-watch] aborted during ${stage}`);
    } else {
      // Static stage/exit/signal metadata only. Child output, endpoint URLs,
      // status bodies and raw error messages are never printed.
      console.error(`[compose-watch] ${stage} failed: ${safeReason(error)}`);
      if (watch) {
        console.error(
          `[compose-watch] owned watch child (exit code=${watch.child.exitCode ?? "none"} signal=${watch.child.signalCode ?? "none"})`,
        );
      }
      console.error(`[compose-watch] environment: ${describeEnvironment(env)}`);
      if (watch && !signal.aborted) {
        // Read-only, bounded guest-loopback control: distinguish an app failure
        // from a host-to-guest forwarding failure without exposing child logs.
        const probe = `import json, pathlib, urllib.request
result = {"httpReady": False, "renamedPresent": False, "originalPresent": False, "linkUp": None}
try:
    result["linkUp"] = pathlib.Path('/sys/class/net/eth0/operstate').read_text().strip() == 'up'
except Exception:
    pass
try:
    with urllib.request.urlopen('http://127.0.0.1:8090/', timeout=3) as response:
        state = json.load(response)
        result["httpReady"] = response.status == 200
        result["renamedPresent"] = 'renamed.txt' in state.get('content', {})
        result["originalPresent"] = 'message.txt' in state.get('content', {})
except Exception:
    pass
print(json.dumps(result))`;
        try {
          const result = await runDocker(composeArgs(project, file, ["exec", "-T", "app", "python3", "-c", probe]), {
            cwd: workdir, env, signal, timeoutMs: 8_000, killGraceMs: 2_000,
          });
          if (result.code === 0) {
            const status = JSON.parse(result.stdout);
            console.error(`[compose-watch] guest control: httpReady=${status.httpReady === true} renamedPresent=${status.renamedPresent === true} originalPresent=${status.originalPresent === true} linkUp=${status.linkUp === null ? "unknown" : status.linkUp === true}`);
          } else {
            console.error(`[compose-watch] guest control unavailable (${describeExit(result)})`);
          }
        } catch {
          console.error("[compose-watch] guest control unavailable");
        }
      }
    }
    process.exitCode ??= 1;
  } finally {
    await cleanup();
    if (process.exitCode === undefined) console.error(`[compose-watch] environment: ${describeEnvironment(env)}`);
  }
}
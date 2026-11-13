#!/usr/bin/env node
// Build-free web app + PostgreSQL + Redis development workflow verification.
//
// The stack uses only cached images. The app's runtime is a read-only bind
// mount; its code and migrations arrive through Compose Watch `sync`. This
// script drives a developer's day: start the stack, write through the app to
// both data stores, edit code (worker reload, same container), add a migration
// (applied once by the dev server, same container), ship the code that uses
// it, restart the app, replace the private gateway while everything keeps
// running, then recreate the stack and prove both stores kept their data on
// ext4 volumes.
//
// Usage: the native gateway fixture invokes this script with no arguments and
// provides DOCKAIR_VERIFY_ROOT=<private temp dir>, DOCKER_HOST=unix://<root>/docker.sock,
// DOCKER_CONFIG=<root>/docker-config and TMPDIR=<root>/tmp. The verifier mints
// its own project name and refuses any other docker daemon or context.

import assert from "node:assert/strict";
import { copyFileSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import {
  abortError,
  assertDockairStatus,
  cleanupArgs,
  composeArgs,
  copyExample,
  createWorkdir,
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
} from "../compose-watch/verify-lib.mjs";

const source = dirname(fileURLToPath(import.meta.url));

const FIXTURE_KIND = "compose-stack";
const WORKDIR_PREFIX = "dockair-compose-stack-";
const PROJECT_PREFIX = "dockair-stack";
const EXAMPLE_ENTRIES = ["compose.yaml", "bootstrap", "src", "migrations", "changes"];
const SERVICES = ["app", "cache", "db"];
const FIRST_MIGRATION = "0001_create_notes";
const SECOND_MIGRATION = "0002_add_note_tag";

// Stopping the stack for the persistence check uses a real grace period, so
// PostgreSQL and Redis shut down cleanly instead of being killed after 1 s.
const STOP_TIMEOUT_SECONDS = "10";
const UP_WAIT_SECONDS = "180";
const TEARDOWN_TIMEOUT_MS = 180_000;
const TEARDOWN_BUDGET_MS = 240_000;
const PS_TIMEOUT_MS = 60_000;
const SETTLE_TIMEOUT_MS = 120_000;
const RECOVERY_TIMEOUT_MS = 90_000;

/**
 * A printable summary of one `/state` answer. Every field is checked against
 * the shape this example's own runtime produces; anything else is withheld.
 */
function describeState(state) {
  if (state === null || typeof state !== "object" || Array.isArray(state)) return "unavailable";
  const pick = (value, pattern) => (typeof value === "string" && pattern.test(value) ? value : value === null ? "null" : "withheld");
  const count = value => (Number.isInteger(value) && value >= 0 ? String(value) : value === null ? "null" : "withheld");
  const migrations = Array.isArray(state.migrations)
    ? state.migrations.map(entry => pick(entry?.version, /^[0-9]{4}_[a-z0-9_]{1,48}$/u)).join(",") || "none"
    : "withheld";
  return [
    `code=${pick(state.code, /^v[0-9]{1,3}$/u)}`,
    `codeError=${pick(state.codeError, /^[A-Za-z]{1,40}$/u)}`,
    `reloader=${pick(state.reloader, /^[a-z]{1,16}$/u)}`,
    `migrationStatus=${pick(state.migrationStatus, /^[a-z]{1,16}$/u)}`,
    `migrations=${migrations}`,
    `notes=${count(state.notes)}`,
    `created=${count(state.created)}`,
    `generation=${count(state.generation)}`,
  ].join(" ");
}

if (process.argv.length > 2) {
  console.error("[compose-stack] refusing positional arguments; this verifier mints its own project name");
  process.exitCode = 2;
} else {
  await main();
}

async function main() {
  const lifecycle = new AbortController();
  const signal = lifecycle.signal;
  const project = uniqueProject(PROJECT_PREFIX);
  const env = inheritedEnv();

  let stage = "fixture";
  let fixture;
  let workdir;
  let file;
  let watch;
  let watchStopping = false;
  let watchExit;
  let base;
  let cleaned = false;

  for (const name of ["SIGINT", "SIGTERM"]) {
    process.once(name, () => {
      if (signal.aborted) return;
      console.error(`[compose-stack] ${name} during ${stage}: aborting, then tearing down only this project`);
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
    if (!base) base = `http://127.0.0.1:${parsePort(await compose(["port", "app", "8080"], { timeoutMs: 60_000 }))}`;
    return base;
  }

  async function state() {
    return httpJson(`${await endpoint()}/state`, { signal });
  }

  async function notes() {
    return httpJson(`${await endpoint()}/notes`, { signal });
  }

  async function createNote(body) {
    return httpJson(`${await endpoint()}/notes`, { signal, body });
  }

  async function containerId(service) {
    const id = await compose(["ps", "-q", service], { timeoutMs: PS_TIMEOUT_MS });
    assert.match(id, /^[0-9a-f]{12,64}$/u, `unexpected ${service} container id`);
    return id;
  }

  async function containerIds() {
    const ids = {};
    for (const service of SERVICES) ids[service] = await containerId(service);
    return ids;
  }

  async function startedAt(id) {
    const result = await runDocker(["inspect", "--format", "{{.State.StartedAt}}", id], { env, timeoutMs: 30_000, signal });
    assert.equal(result.code, 0, `docker inspect failed (${describeExit(result)})`);
    const value = result.stdout.trim();
    assert.ok(value.length > 0, "container inspect returned no StartedAt");
    return value;
  }

  /** Names of this project's volumes. A read-only listing, filtered here. */
  async function projectVolumes() {
    const result = await runDocker(["volume", "ls", "--format", "{{.Name}}"], { env, timeoutMs: PS_TIMEOUT_MS, signal });
    if (result.code !== 0) throw fail(stage, `docker volume ls failed (${describeExit(result)})`);
    return result.stdout
      .split("\n")
      .map(line => line.trim())
      .filter(name => name.startsWith(`${project}_`))
      .sort();
  }

  async function assertNoContainers(label) {
    const remaining = await compose(["ps", "-a", "-q"], { timeoutMs: PS_TIMEOUT_MS });
    assert.equal(remaining, "", `${label}: the owned project must have no containers`);
  }

  /**
   * Wait until `accept(state)` holds for two consecutive reads with the same
   * boot token and worker generation, so a reload or restart still in progress
   * is never mistaken for the settled result. A timeout reports the last state
   * through `describeState`, which prints only checked, fixture-shaped values.
   */
  async function settle(label, accept = () => true, timeoutMs = SETTLE_TIMEOUT_MS) {
    let previous;
    let last;
    try {
      await waitFor(
        async () => {
          const current = await state();
          const settled =
            accept(current) &&
            previous !== undefined &&
            accept(previous) &&
            current.boot === previous.boot &&
            current.generation === previous.generation;
          previous = current;
          last = current;
          return settled;
        },
        { timeoutMs, intervalMs: 1_000, signal, label },
      );
    } catch (error) {
      if (error?.name === "AbortError") throw error;
      throw fail(stage, `${safeReason(error)}; last state: ${describeState(last)}`);
    }
    return last;
  }

  function versions(current) {
    return current.migrations.map(migration => migration.version);
  }

  /** Replace exactly one occurrence in a synced source file, like an editor save. */
  function editSource(relative, from, to) {
    const path = join(workdir, relative);
    const text = readFileSync(path, "utf8");
    assert.equal(text.split(from).length, 2, `${relative} must contain exactly one ${from}`);
    writeFileSync(path, text.replace(from, to));
  }

  async function stopWatch() {
    if (!watch) return;
    watchStopping = true;
    const exit = await terminateWatch(watch.child, { graceMs: 10_000, killGraceMs: 10_000 });
    console.error(
      `[compose-stack] stopped the owned watch process (exit code=${exit.code ?? "none"} signal=${exit.signal ?? "none"} escalated=${exit.escalated})`,
    );
    watch = undefined;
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
          watchStopping = true;
          await terminateWatch(watch.child, { graceMs: 10_000, killGraceMs: 10_000 });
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
          removeWorkdir(workdir, fixture?.tmp, WORKDIR_PREFIX);
        } catch (error) {
          problems.push(error);
        }
      }
      if (fixture) {
        try {
          removeControlFiles(fixture);
        } catch (error) {
          problems.push(error);
        }
      }
    } finally {
      clearTimeout(budget);
    }
    for (const problem of problems) console.error(`[compose-stack] cleanup failed: ${safeReason(problem)}`);
    if (problems.length > 0 && process.exitCode === undefined) process.exitCode = 1;
  }

  try {
    enter("fixture");
    fixture = validateVerifyRoot(env, FIXTURE_KIND);
    if (!fixture.restartSupported) throw fail("fixture", "the stack verifier needs a fixture that declares restartSupported");
    await assertDockairStatus(fixture, { signal });
    if (signal.aborted) throw abortError(signal);

    enter("workdir");
    workdir = createWorkdir(fixture.tmp, WORKDIR_PREFIX);
    file = join(workdir, "compose.yaml");
    copyExample(source, workdir, EXAMPLE_ENTRIES, WORKDIR_PREFIX);

    enter("config");
    await compose(["config", "--quiet"], { timeoutMs: 60_000 });

    enter("up");
    // Health dependencies: the app starts only after PostgreSQL and Redis are
    // healthy, and is itself healthy only once it reaches both by service name.
    await compose(["up", "-d", "--wait", "--wait-timeout", UP_WAIT_SECONDS]);

    enter("boot");
    const boot = await state();
    assert.equal(boot.reloader, "inotify", "the dev server must hold a kernel inotify watch on the source directory");
    assert.equal(boot.code, null, "application code must arrive through Compose Watch, not the image or a bind mount");
    assert.deepEqual(boot.migrations, [], "no migration may be applied before Compose Watch delivers one");
    assert.equal(boot.notes, null, "the notes table must not exist before its migration");
    assert.equal(boot.created, 0, "the Redis counter must start empty");

    enter("watch");
    watch = spawnWatch(composeArgs(project, file, ["watch", "--no-up"]), { cwd: workdir, env });
    if (!(await watch.spawned)) throw fail("watch", "the owned watch process failed to start");
    const onWatchClose = (code, exitSignal) => {
      if (cleaned || watchStopping || signal.aborted) return;
      watchExit = { code: code ?? null, signal: exitSignal ?? null };
      console.error(
        `[compose-stack] the owned watch process exited before verification completed (exit code=${watchExit.code ?? "none"} signal=${watchExit.signal ?? "none"})`,
      );
      lifecycle.abort("owned watch exited");
    };
    watch.child.once("close", onWatchClose);
    if (watch.child.exitCode !== null || watch.child.signalCode !== null) {
      onWatchClose(watch.child.exitCode, watch.child.signalCode);
      if (!signal.aborted) throw fail("watch", "the owned watch process exited immediately");
    }

    enter("initial sync");
    // Initial sync copies the code and the first migration without restarting
    // the service; the dev server applies the migration and loads the code.
    const synced = await settle(
      "initial code and migration sync",
      current => current.code === "v1" && versions(current).join(",") === FIRST_MIGRATION && current.notes === 0,
    );
    assert.equal(synced.boot, boot.boot, "initial sync must not restart the container");
    assert.ok(synced.generation > boot.generation, "initial sync must reach the app through a worker reload");
    assert.equal(synced.codeError, null);
    assert.equal(synced.migrationStatus, "ok");
    assert.equal(synced.reloader, "inotify");

    enter("writes");
    const first = await createNote({ body: "first note" });
    assert.equal(first.version, "v1");
    assert.equal(first.body, "first note");
    assert.equal(first.created, 1, "the Redis counter must count the first note");
    const second = await createNote({ body: "second note" });
    assert.ok(second.id > first.id, "PostgreSQL must assign increasing ids");
    assert.equal(second.created, 2);
    const listed = await notes();
    assert.equal(listed.cached, false, "the first list after a write must come from PostgreSQL");
    assert.deepEqual(
      listed.notes,
      [
        { id: first.id, body: "first note" },
        { id: second.id, body: "second note" },
      ],
    );
    const cachedList = await notes();
    assert.equal(cachedList.cached, true, "the next list must be served from the Redis cache");
    assert.deepEqual(cachedList.notes, listed.notes);
    const written = await state();
    assert.equal(written.notes, 2);
    assert.equal(written.created, 2);

    enter("code reload");
    const appId = await containerId("app");
    const appStarted = await startedAt(appId);
    editSource("src/routes.py", 'VERSION = "v1"', 'VERSION = "v2"');
    const reloaded = await settle("the edited code to be served by a new worker", current => current.code === "v2");
    assert.equal(reloaded.boot, synced.boot, "a code edit must not restart the container's dev server");
    assert.ok(reloaded.generation > synced.generation, "a code edit must start a new worker generation");
    assert.notEqual(reloaded.pid, synced.pid, "a code edit must start a new worker process");
    assert.equal(await containerId("app"), appId, "a code edit must keep the same container");
    assert.equal(await startedAt(appId), appStarted, "a code edit must keep the same container start time");
    const reloadedList = await notes();
    assert.equal(reloadedList.version, "v2");
    assert.equal(reloadedList.cached, false, "the new version must not reuse the previous version's cache entry");
    assert.deepEqual(reloadedList.notes, listed.notes, "a worker reload must keep the stored notes");

    enter("migration");
    copyFileSync(join(workdir, "changes", `${SECOND_MIGRATION}.sql`), join(workdir, "migrations", `${SECOND_MIGRATION}.sql`));
    const migrated = await settle(
      "the dev server to apply the new migration",
      current => versions(current).join(",") === `${FIRST_MIGRATION},${SECOND_MIGRATION}`,
    );
    assert.equal(migrated.migrationStatus, "ok");
    assert.equal(migrated.boot, reloaded.boot, "a migration must be applied without restarting the container");
    assert.ok(migrated.generation > reloaded.generation, "a migration must be followed by a new worker");
    assert.equal(await containerId("app"), appId);
    assert.equal(await startedAt(appId), appStarted, "a migration must keep the same container start time");
    assert.deepEqual(migrated.migrations[0], synced.migrations[0], "the first migration must not be applied again");
    assert.equal(migrated.code, "v2", "the code must be unchanged by a migration");
    assert.equal(migrated.notes, 2);

    enter("code using the migration");
    copyFileSync(join(workdir, "changes", "routes.py"), join(workdir, "src", "routes.py"));
    await settle("the tag-aware code to be served", current => current.code === "v3");
    const tagged = await createNote({ body: "tagged note", tag: "infra" });
    assert.equal(tagged.version, "v3");
    assert.equal(tagged.tag, "infra");
    assert.equal(tagged.created, 3);
    const taggedList = await notes();
    assert.deepEqual(
      taggedList.notes.map(note => [note.body, note.tag]),
      [
        ["first note", "general"],
        ["second note", "general"],
        ["tagged note", "infra"],
      ],
      "existing rows must receive the migration's default tag",
    );

    enter("app restart");
    const beforeRestart = await settle("a settled state before restarting the app", current => current.code === "v3");
    await compose(["restart", "app"]);
    base = undefined;
    const restarted = await settle(
      "the restarted app to serve again",
      current => current.boot !== beforeRestart.boot && current.code === "v3",
    );
    assert.equal(await containerId("app"), appId, "a restart must keep the same container");
    assert.notEqual(await startedAt(appId), appStarted, "a restart must produce a new container start time");
    assert.equal(restarted.code, "v3", "synced code must survive the container restart");
    assert.deepEqual(restarted.migrations, migrated.migrations, "a restart must not apply any migration again");
    assert.equal(restarted.notes, 3);
    assert.equal(restarted.created, 3);

    enter("gateway recovery");
    // The native fixture replaces only its own GatewayServer, on the same
    // socket and Store, through the test-only file handshake. The guests, their
    // data and the owned watch process are not touched.
    const idsBefore = await containerIds();
    const beforeRecovery = await settle("a settled state before the gateway restart");
    const recovery = await requestGatewayRestart(fixture, { timeoutMs: RECOVERY_TIMEOUT_MS, signal });
    assert.equal(recovery.ready, true, "the fixture must acknowledge that its private gateway is ready again");
    assert.equal(watchExit, undefined, "replacing the private gateway must not end the owned watch process");
    base = undefined;
    const afterRecovery = await settle("the app to answer through the replaced gateway");
    assert.equal(afterRecovery.boot, beforeRecovery.boot, "a gateway restart must not restart the app");
    assert.equal(afterRecovery.pid, beforeRecovery.pid, "the same worker process must still be serving");
    assert.deepEqual(await containerIds(), idsBefore, "every container identity must survive a gateway restart");
    const afterGateway = await createNote({ body: "after gateway restart", tag: "recovery" });
    assert.equal(afterGateway.created, 4, "the app must still reach PostgreSQL and Redis by service name");
    editSource("src/routes.py", 'VERSION = "v3"', 'VERSION = "v4"');
    const recovered = await settle("a code edit to be delivered after the gateway restart", current => current.code === "v4");
    assert.equal(recovered.boot, beforeRecovery.boot, "a post-recovery code edit must not restart the container");
    assert.equal(recovered.notes, 4);
    console.log(
      `compose-stack-recovery-ok: project ${project}: the private gateway was replaced while app, PostgreSQL, Redis and the owned watch process kept running; identities, data and code reload preserved`,
    );

    enter("recreate");
    await stopWatch();
    const idsBeforeDown = await containerIds();
    await compose(["down", "--timeout", STOP_TIMEOUT_SECONDS]);
    await assertNoContainers("down without --volumes");
    assert.deepEqual(
      await projectVolumes(),
      [`${project}_cache`, `${project}_database`],
      "down without --volumes must keep both data volumes",
    );
    await compose(["up", "-d", "--wait", "--wait-timeout", UP_WAIT_SECONDS]);
    base = undefined;
    const idsAfterUp = await containerIds();
    for (const service of SERVICES) {
      assert.notEqual(idsAfterUp[service], idsBeforeDown[service], `${service} must be a new container after down/up`);
    }
    const recreated = await settle("the recreated stack to serve");
    assert.deepEqual(recreated.migrations, migrated.migrations, "PostgreSQL must keep the migration history");
    assert.equal(recreated.notes, 4, "PostgreSQL must keep every note on its ext4 volume");
    assert.equal(recreated.created, 4, "Redis must reload its counter from the append-only file");
    assert.equal(recreated.code, null, "Watch-delivered code belongs to the old container, not to the image");

    enter("teardown");
    await compose(["down", "--timeout", STOP_TIMEOUT_SECONDS, "--volumes"], { timeoutMs: TEARDOWN_TIMEOUT_MS });
    await assertNoContainers("down --volumes");
    assert.deepEqual(await projectVolumes(), [], "down --volumes must remove both project volumes");

    console.log(
      `compose-stack-ok: build-free images, project ${project}: health-gated startup, PostgreSQL and Redis by service name, Watch code reload, Watch-delivered migrations applied once, app restart, persistence across down/up and project-only teardown`,
    );
  } catch (error) {
    if (signal.aborted) {
      console.error(`[compose-stack] aborted during ${stage}`);
    } else {
      // Static stage/exit metadata and service states only. Child output,
      // endpoint URLs and raw error messages are never printed.
      console.error(`[compose-stack] ${stage} failed: ${safeReason(error)}`);
      if (watch) {
        console.error(
          `[compose-stack] owned watch child (exit code=${watch.child.exitCode ?? "none"} signal=${watch.child.signalCode ?? "none"})`,
        );
      }
      console.error(`[compose-stack] environment: ${describeEnvironment(env)}`);
      if (workdir && file) {
        try {
          const result = await runDocker(composeArgs(project, file, ["ps", "-a", "--format", "json"]), {
            cwd: workdir, env, timeoutMs: 15_000, killGraceMs: 2_000,
          });
          const rows = result.code === 0 ? result.stdout.split("\n").filter(Boolean).map(line => JSON.parse(line)) : [];
          for (const row of rows) {
            const service = SERVICES.includes(row.Service) ? row.Service : "other";
            const word = value => (typeof value === "string" && /^[a-z]{0,16}$/u.test(value) ? value || "none" : "other");
            const exitCode = Number.isInteger(row.ExitCode) ? row.ExitCode : "none";
            console.error(`[compose-stack] service ${service}: state=${word(row.State)} health=${word(row.Health)} exit=${exitCode}`);
          }
        } catch {
          console.error("[compose-stack] service states unavailable");
        }
      }
    }
    process.exitCode ??= 1;
  } finally {
    await cleanup();
  }
}

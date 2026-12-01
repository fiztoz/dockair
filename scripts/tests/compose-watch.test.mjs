import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { chmod, mkdir, mkdtemp, readdir, readFile, rename, rm, stat, symlink, writeFile } from "node:fs/promises";
import { createServer as createHttpServer } from "node:http";
import { createServer as createSocketServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { node, test } from "./test-harness.mjs";
import {
  BoundedLog,
  RESTART_REQUEST_FILE,
  RESTART_RESPONSE_FILE,
  StageError,
  assertControlId,
  assertDockairStatus,
  assertProject,
  assertRemovablePath,
  awaitControlResponse,
  cleanupArgs,
  composeArgs,
  controlId,
  copyExample,
  createWorkdir,
  describeExit,
  describeEnvironment,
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
  writeControlRequest,
  WORKDIR_PREFIX,
} from "../../examples/compose-watch/verify-lib.mjs";

const example = fileURLToPath(new URL("../../examples/compose-watch/", import.meta.url));
const verifier = fileURLToPath(new URL("../../examples/compose-watch/verify.mjs", import.meta.url));
const project = "dockair-watch-test";
const composeFile = "/tmp/dockair-watch-test/compose.yaml";

const secretMarker = ["SECRET", "TOKEN"].join("_") + "=leaked-value";

/** A fake `docker` on PATH: offline child-process behaviour without a daemon. */
async function fakeDocker(body) {
  const directory = await mkdtemp(join(tmpdir(), "dockair-watch-fake-"));
  const binary = join(directory, "docker");
  await writeFile(binary, `#!${node}\n${body}\n`);
  await chmod(binary, 0o755);
  return { directory, env: { ...process.env, PATH: `${directory}:${process.env.PATH}` } };
}

function alive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

const defaultStatus = state => ({ version: "test", runtime: "ready", dataDir: state });

/**
 * An isolated Unix-socket fixture root shaped exactly like the native gateway
 * fixture: private root, docker.sock, docker-config, tmp and fixture.json.
 */
async function fixtureRoot({ status = defaultStatus, restartSupported } = {}) {
  const root = await mkdtemp(join(tmpdir(), "dockair-watch-root-"));
  await chmod(root, 0o700);
  const tmp = join(root, "tmp");
  const dockerConfig = join(root, "docker-config");
  const socketPath = join(root, "docker.sock");
  const state = join(root, "state");
  await mkdir(tmp, { mode: 0o700 });
  await mkdir(dockerConfig, { mode: 0o700 });
  const descriptor = { kind: "compose-watch", dataDir: state };
  if (restartSupported !== undefined) descriptor.restartSupported = restartSupported;
  await writeFile(join(root, "fixture.json"), `${JSON.stringify(descriptor)}\n`);
  const server = createHttpServer((request, response) => {
    if (request.url !== "/dockair/status") {
      response.writeHead(404);
      response.end();
      return;
    }
    response.writeHead(200, { "content-type": "application/json" });
    response.end(JSON.stringify(status(state)));
  });
  await new Promise((resolvePromise, reject) => {
    server.once("error", reject);
    server.listen(socketPath, resolvePromise);
  });
  const base = {
    DOCKAIR_VERIFY_ROOT: root,
    DOCKER_HOST: `unix://${socketPath}`,
    DOCKER_CONFIG: dockerConfig,
    TMPDIR: tmp,
  };
  return {
    root,
    tmp,
    dockerConfig,
    socketPath,
    state,
    env: (overrides = {}) => {
      const merged = { ...base, ...overrides };
      for (const key of Object.keys(merged)) if (merged[key] === undefined) delete merged[key];
      return merged;
    },
    close: async () => {
      await new Promise(resolvePromise => server.close(resolvePromise));
      await rm(root, { recursive: true, force: true });
    },
  };
}

/** Run examples/compose-watch/verify.mjs as the native fixture would. */
function runVerifier(env) {
  const child = spawn(node, [verifier], { env: { ...env, PATH: env.PATH ?? process.env.PATH }, stdio: ["ignore", "pipe", "pipe"] });
  let stdout = "";
  let stderr = "";
  child.stdout.setEncoding("utf8");
  child.stderr.setEncoding("utf8");
  child.stdout.on("data", chunk => {
    if (stdout.length < 16 * 1024) stdout += chunk;
  });
  child.stderr.on("data", chunk => {
    if (stderr.length < 16 * 1024) stderr += chunk;
  });
  const exit = new Promise(resolvePromise => child.once("close", (code, signal) => resolvePromise({ code, signal })));
  return { child, exit, output: () => `${stdout}${stderr}` };
}

test("compose arguments stay project-scoped and never build, pull or prune", () => {
  assert.deepEqual(composeArgs(project, composeFile, ["up", "-d", "--wait"]), [
    "compose",
    "--ansi",
    "never",
    "-p",
    project,
    "-f",
    composeFile,
    "up",
    "-d",
    "--wait",
  ]);
  for (const rejected of [
    ["up", "--build"],
    ["up", "--pull"],
    ["watch", "--prune"],
    ["down", "--rmi", "local"],
    ["--context", "desktop-linux"],
    ["system", "prune"],
    ["builder", "prune"],
    ["image", "prune"],
    ["network", "rm", "x"],
  ]) {
    assert.throws(() => composeArgs(project, composeFile, rejected), /refusing/, `${rejected.join(" ")} must be refused`);
  }
  for (const invalid of ["", "Dockair-Watch", "dockair_watch", "../escape", "other-project", "-leading"]) {
    assert.throws(() => assertProject(invalid), /project name/, `${JSON.stringify(invalid)} must be refused`);
  }
  assert.throws(() => assertProject(`dockair-${"a".repeat(64)}`), /longer than/);
  assert.throws(() => composeArgs(project, "", ["up"]), /compose file/);
  assert.throws(() => composeArgs(project, composeFile, []), /subcommand/);
});

test("teardown removes only this project and requests no image cleanup", () => {
  const args = cleanupArgs(project, composeFile);
  assert.deepEqual(args.slice(-4), ["down", "--timeout", "1", "--volumes"]);
  assert.ok(args.includes("-p") && args.includes(project) && args.includes("-f") && args.includes(composeFile));
  for (const forbidden of ["--rmi", "--prune", "--build", "--pull", "prune"]) {
    assert.ok(!args.includes(forbidden), `teardown must not include ${forbidden}`);
  }
});

test("only loopback published addresses are accepted", () => {
  assert.equal(parsePort("127.0.0.1:54321\n"), 54321);
  assert.equal(parsePort("127.0.0.1:1"), 1);
  for (const rejected of ["0.0.0.0:8080", "[::]:8080", "192.168.1.5:8080", ":8080", "127.0.0.1:", "127.0.0.1:70000", ""]) {
    assert.throws(() => parsePort(rejected), /unexpected published address|out of range/, JSON.stringify(rejected));
  }
});

test("every project name is minted internally and stays owned", () => {
  const first = uniqueProject();
  const second = uniqueProject();
  assert.match(first, /^dockair-watch-[0-9a-f]{10}$/u);
  assert.notEqual(first, second, "each run must get its own project");
  assert.equal(assertProject(first), first);
  assert.ok(!first.includes("/") && !first.includes(".."), "a project name is never a path");
});

test("bounded logs keep the tail, cap the size and never pretend to mask secrets", () => {
  const log = new BoundedLog(32);
  log.push("first-line-that-is-long\n");
  log.push("second\n");
  log.push("third\n");
  assert.ok(log.size <= 32, `bounded size ${log.size}`);
  assert.ok(log.dropped > 0, "earlier bytes must be reported as dropped");
  assert.match(log.text(), /third\n$/u);
  assert.equal(log.safe, undefined, "there is no masked printer: arbitrary child text is never printed");
});

test("diagnostics print static metadata instead of child output or raw errors", () => {
  assert.equal(safeReason(new StageError("up", "docker compose up failed")), "docker compose up failed");
  const upstream = new Error(`request to http://127.0.0.1:9/ failed: ${secretMarker}`);
  const reason = safeReason(upstream);
  assert.equal(reason, "Error (details withheld)");
  assert.doesNotMatch(reason, /leaked-value|127\.0\.0\.1/u);

  const generated = new assert.AssertionError({ actual: `${secretMarker}`, expected: "x" });
  assert.doesNotMatch(safeReason(generated), /leaked-value/u, "generated assertion diffs are withheld");
  const authored = new Error();
  authored.name = "AssertionError";
  authored.generatedMessage = false;
  authored.message = "sync must not remove a deleted file";
  assert.equal(safeReason(authored), "sync must not remove a deleted file");

  assert.equal(describeExit({ code: 0, signal: null, timedOut: false }), "exit code=0 signal=none");
  assert.equal(describeExit({ code: null, signal: "SIGKILL", timedOut: true }), "exit code=none signal=SIGKILL timed out");
  assert.equal(describeExit(null), "no result");

  // Only presence is reported, never a value: a fixture path is not a secret,
  // but the same reporter is used for anything that reaches it.
  assert.equal(
    describeEnvironment({ DOCKER_CONFIG: "/secret/config", DOCKER_HOST: "unix:///secret/docker.sock" }),
    "DOCKER_CONFIG=inherited DOCKER_HOST=inherited DOCKER_CONTEXT=unset DOCKER_TLS_VERIFY=unset DOCKER_CERT_PATH=unset",
  );
});

test("inherited environment never rewrites Docker client configuration", () => {
  const env = inheritedEnv({ COMPOSE_ANSI: "never" });
  for (const key of ["DOCKER_CONFIG", "DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_TLS_VERIFY", "DOCKER_CERT_PATH"]) {
    assert.equal(env[key], process.env[key], `${key} must be inherited unchanged`);
  }
  assert.equal(env.DOCKER_CLI_HINTS, "false");
  assert.equal(env.COMPOSE_ANSI, "never");
  for (const key of ["DOCKER_HOST", "DOCKER_CONFIG", "DOCKER_CONTEXT"]) {
    assert.throws(() => inheritedEnv({ [key]: "/tmp/elsewhere" }), /refusing to override/);
  }
  assert.throws(() => inheritedEnv({ [`${["API", "KEY"].join("_")}`]: "x" }), /secret-shaped/);
});

test("waitFor resolves, reports labels on timeout and honours cancellation", async () => {
  let attempts = 0;
  await waitFor(() => ++attempts >= 3, { timeoutMs: 5_000, intervalMs: 10, label: "three attempts" });
  assert.equal(attempts, 3);
  await assert.rejects(
    waitFor(() => false, { timeoutMs: 60, intervalMs: 10, label: "never true" }),
    /timed out after 60ms waiting for never true/u,
  );
  await assert.rejects(
    waitFor(
      () => {
        throw new Error(`${secretMarker} at http://127.0.0.1:9/`);
      },
      { timeoutMs: 50, intervalMs: 10, label: "probe" },
    ),
    error => {
      assert.match(error.message, /timed out .*probe \(last error: Error \(details withheld\)\)/u);
      assert.doesNotMatch(error.message, /leaked-value/u, "a probe error must not leak its message");
      return true;
    },
  );
  await assert.rejects(
    waitFor(() => {
      throw new StageError("probe", "guest endpoint answered 503");
    }, { timeoutMs: 40, intervalMs: 10, label: "probe" }),
    /last error: guest endpoint answered 503/u,
  );
  const controller = new AbortController();
  const pending = waitFor(() => false, { timeoutMs: 5_000, intervalMs: 10, signal: controller.signal, label: "aborted" });
  setTimeout(() => controller.abort("SIGINT"), 20);
  await assert.rejects(pending, error => error.name === "AbortError" && /aborted: SIGINT/u.test(error.message));
});

test("runDocker bounds output, reports the exit and reaps a child on timeout", async t => {
  const { directory, env } = await fakeDocker(`
    process.stdout.write('x'.repeat(4096));
    process.stderr.write(${JSON.stringify(`${secretMarker}\n`)});
    setInterval(() => {}, 1000);
  `);
  t.after(() => rm(directory, { recursive: true, force: true }));
  const result = await runDocker(["compose", "watch"], { env, timeoutMs: 1_500, logLimit: 256, killGraceMs: 2_000 });
  assert.equal(result.timedOut, true, "timeout must be reported");
  assert.equal(result.code, null);
  assert.equal(result.signal, "SIGTERM");
  assert.ok(result.stdout.length <= 256, `bounded stdout ${result.stdout.length}`);
  assert.match(result.stderr, /leaked-value/u, "raw capture stays available internally");
  assert.equal(result.output, undefined, "there is no print-anything result helper");
  assert.doesNotMatch(describeExit(result), /leaked-value|xxxx/u);
});

test("runDocker escalates to SIGKILL and leaves no child behind", async t => {
  const { directory, env } = await fakeDocker(`
    require('node:fs').writeFileSync(process.env.FAKE_PID_FILE, String(process.pid));
    process.on('SIGTERM', () => {});
    setInterval(() => {}, 1000);
  `);
  const pidFile = join(directory, "pid");
  t.after(() => rm(directory, { recursive: true, force: true }));
  const result = await runDocker(["compose", "watch"], {
    env: { ...env, FAKE_PID_FILE: pidFile },
    timeoutMs: 1_500,
    killGraceMs: 500,
  });
  assert.equal(result.timedOut, true);
  assert.equal(result.signal, "SIGKILL");
  const pid = Number((await readFile(pidFile, "utf8")).trim());
  assert.ok(pid > 0);
  await waitFor(() => !alive(pid), { timeoutMs: 5_000, intervalMs: 20, label: "child process to disappear" });
});

test("runDocker rejects an abort only after reaping the child", async t => {
  const { directory, env } = await fakeDocker(`
    require('node:fs').writeFileSync(process.env.FAKE_PID_FILE, String(process.pid));
    setInterval(() => {}, 1000);
  `);
  const pidFile = join(directory, "pid");
  t.after(() => rm(directory, { recursive: true, force: true }));
  const controller = new AbortController();
  const pending = runDocker(["compose", "up"], {
    env: { ...env, FAKE_PID_FILE: pidFile },
    timeoutMs: 30_000,
    signal: controller.signal,
  });
  await waitFor(() => existsSync(pidFile), { timeoutMs: 5_000, intervalMs: 20, label: "fake docker to start" });
  const pid = Number((await readFile(pidFile, "utf8")).trim());
  controller.abort("SIGINT");
  await assert.rejects(pending, error => error.name === "AbortError");
  assert.equal(alive(pid), false, "the aborted child must be reaped before the rejection is observed");
});

test("runDocker reports a spawn failure without echoing a path", async () => {
  const empty = await mkdtemp(join(tmpdir(), "dockair-watch-empty-"));
  try {
    await assert.rejects(runDocker(["compose", "config"], { env: { ...process.env, PATH: empty } }), error => {
      assert.equal(error.safe, true);
      assert.match(error.message, /docker (child process failed to start|could not be started)/u);
      assert.doesNotMatch(error.message, new RegExp(empty, "u"));
      return true;
    });
  } finally {
    await rm(empty, { recursive: true, force: true });
  }
});

test("waitFor rethrows a cancelled check instead of retrying it", async () => {
  const started = Date.now();
  await assert.rejects(
    waitFor(
      () => {
        const error = new Error("aborted: SIGINT");
        error.name = "AbortError";
        throw error;
      },
      { timeoutMs: 5_000, intervalMs: 10, label: "cancelled probe" },
    ),
    error => error.name === "AbortError",
  );
  assert.ok(Date.now() - started < 1_000, "a cancelled check must not spin until the deadline");
});

test("httpJson bounds its request and reports static reasons only", async t => {
  // A guest stand-in that is always closed explicitly: no daemon involved.
  const server = createHttpServer((request, response) => {
    if (request.url === "/slow") return;
    if (request.url === "/status") {
      response.writeHead(503);
      response.end("upstream detail must never be printed");
      return;
    }
    if (request.url === "/garbage") {
      response.writeHead(200, { "content-type": "application/json" });
      response.end(`${secretMarker}`);
      return;
    }
    response.writeHead(200, { "content-type": "application/json" });
    response.end(JSON.stringify({ ok: true }));
  });
  await new Promise(resolvePromise => server.listen(0, "127.0.0.1", resolvePromise));
  t.after(async () => {
    server.closeAllConnections();
    await new Promise(resolvePromise => server.close(resolvePromise));
  });
  const base = `http://127.0.0.1:${server.address().port}`;

  assert.deepEqual(await httpJson(`${base}/ok`, { timeoutMs: 5_000 }), { ok: true });
  await assert.rejects(httpJson(`${base}/status`, { timeoutMs: 5_000 }), error => {
    assert.match(error.message, /guest endpoint answered 503/u);
    assert.doesNotMatch(error.message, /upstream detail/u, "a status body must never be echoed");
    return true;
  });
  await assert.rejects(httpJson(`${base}/garbage`, { timeoutMs: 5_000 }), error => {
    assert.match(error.message, /invalid JSON/u);
    assert.doesNotMatch(error.message, /leaked-value/u, "a response body must never be echoed");
    return true;
  });
  const started = Date.now();
  await assert.rejects(httpJson(`${base}/slow`, { timeoutMs: 150 }), /guest endpoint request timed out/u);
  assert.ok(Date.now() - started < 3_000, "the request timeout must be bounded");

  const controller = new AbortController();
  const pending = httpJson(`${base}/slow`, { timeoutMs: 30_000, signal: controller.signal });
  setTimeout(() => controller.abort("SIGTERM"), 20);
  await assert.rejects(pending, error => error.name === "AbortError");
  await assert.rejects(httpJson(`${base}/ok`, { timeoutMs: 0 }), /positive integer/u);
});

test("terminateWatch reaps a graceful watch child", async t => {
  const { directory, env } = await fakeDocker("setInterval(() => {}, 1000);");
  t.after(() => rm(directory, { recursive: true, force: true }));
  const watch = spawnWatch(composeArgs(project, composeFile, ["watch", "--no-up"]), { env });
  assert.equal(await watch.spawned, true);
  const started = Date.now();
  const exit = await terminateWatch(watch.child, { graceMs: 5_000 });
  assert.equal(exit.escalated, false);
  assert.equal(exit.signal, "SIGTERM");
  assert.ok(Date.now() - started < 2_000, "a graceful reap must not wait out the whole grace period");
  assert.ok(watch.log instanceof BoundedLog);
});

test("terminateWatch escalates when the watch child ignores SIGTERM", async t => {
  const { directory, env } = await fakeDocker(`
    process.on('SIGTERM', () => {});
    require('node:fs').writeFileSync(process.env.FAKE_PID_FILE, String(process.pid));
    setInterval(() => {}, 1000);
  `);
  const pidFile = join(directory, "pid");
  t.after(() => rm(directory, { recursive: true, force: true }));
  const watch = spawnWatch(composeArgs(project, composeFile, ["watch", "--no-up"]), { env: { ...env, FAKE_PID_FILE: pidFile } });
  await waitFor(() => existsSync(pidFile), { timeoutMs: 5_000, intervalMs: 20, label: "fake watch to start" });
  const exit = await terminateWatch(watch.child, { graceMs: 250, killGraceMs: 5_000 });
  assert.equal(exit.escalated, true);
  assert.equal(exit.signal, "SIGKILL");
  const pid = Number((await readFile(pidFile, "utf8")).trim());
  await waitFor(() => !alive(pid), { timeoutMs: 5_000, intervalMs: 20, label: "watch process to disappear" });
});

test("a watch child that cannot spawn is reported and still reaps cleanly", async () => {
  const empty = await mkdtemp(join(tmpdir(), "dockair-watch-empty-"));
  try {
    const watch = spawnWatch(composeArgs(project, composeFile, ["watch", "--no-up"]), {
      env: { ...process.env, PATH: empty },
    });
    assert.equal(await watch.spawned, false);
    assert.match(watch.log.text(), /failed to start/u);
    const exit = await terminateWatch(watch.child, { graceMs: 50, killGraceMs: 100 });
    assert.equal(exit.code, -2, "Node reports a failed spawn as a negative errno code");
    assert.equal(exit.escalated, false, "a child that never spawned is not signalled");
  } finally {
    await rm(empty, { recursive: true, force: true });
  }
});

test("workdir cleanup refuses paths this verifier does not own", async t => {
  const owned = createWorkdir();
  assert.match(owned, new RegExp(`${WORKDIR_PREFIX}[A-Za-z0-9]{6}$`, "u"));
  assert.equal(assertRemovablePath(owned), owned);
  removeWorkdir(owned);
  assert.equal(existsSync(owned), false);

  const stray = await mkdtemp(join(tmpdir(), "dockair-stray-"));
  t.after(() => rm(stray, { recursive: true, force: true }));
  for (const rejected of [
    "/",
    tmpdir(),
    stray,
    join(stray, "dockair-compose-watch-abcdef"),
    join(tmpdir(), "dockair-compose-watch-abcdef", "nested"),
    join(tmpdir(), "dockair-compose-watch-abcdef", "..", "escape"),
    "",
  ]) {
    assert.throws(() => removeWorkdir(rejected), /refusing to remove|workdir path/, JSON.stringify(rejected));
  }
  assert.throws(() => removeWorkdir(undefined), /workdir path/);
  assert.ok(existsSync(stray), "rejected cleanup must not delete the stray directory");
});

test("copyExample copies only the fixture entries into a private workdir", async t => {
  const workdir = createWorkdir();
  t.after(() => rm(workdir, { recursive: true, force: true }));
  const copied = copyExample(example, workdir);
  assert.deepEqual(copied, ["compose.yaml", "bootstrap", "watch"]);
  assert.deepEqual((await readdir(workdir)).sort(), ["bootstrap", "compose.yaml", "watch"]);
  assert.equal(existsSync(join(workdir, "verify.mjs")), false);
  assert.equal(existsSync(join(workdir, "verify-lib.mjs")), false);
  assert.ok(existsSync(join(workdir, "bootstrap", "app.py")));
  assert.ok(existsSync(join(workdir, "watch", "content", "message.txt")));
  assert.throws(() => copyExample(example, join(workdir, "nested")), /refusing to remove/);
});

test("the private fixture root is accepted and described without side effects", async t => {
  const fixture = await fixtureRoot();
  t.after(() => fixture.close());
  const before = (await readdir(fixture.root)).sort();
  const descriptor = validateVerifyRoot(fixture.env());
  assert.deepEqual(descriptor, {
    root: fixture.root,
    socket: fixture.socketPath,
    dockerHost: `unix://${fixture.socketPath}`,
    dockerConfig: fixture.dockerConfig,
    tmp: fixture.tmp,
    dataDir: fixture.state,
    kind: "compose-watch",
    restartSupported: false,
  });
  assert.ok(Object.isFrozen(descriptor));
  assert.deepEqual((await readdir(fixture.root)).sort(), before, "validation must not create or remove anything");

  const status = await assertDockairStatus(descriptor, { timeoutMs: 5_000 });
  assert.equal(status.runtime, "ready");
  assert.equal(status.dataDir, fixture.state);
});

test("the fixture gate rejects ordinary daemons and mismatched paths before any mutation", async t => {
  const fixture = await fixtureRoot();
  const plain = await mkdtemp(join(tmpdir(), "dockair-watch-plain-"));
  t.after(async () => {
    await fixture.close();
    await rm(plain, { recursive: true, force: true });
  });
  const before = (await readdir(fixture.root)).sort();

  const noRoot = fixture.env();
  delete noRoot.DOCKAIR_VERIFY_ROOT;
  assert.throws(() => validateVerifyRoot(noRoot), /DOCKAIR_VERIFY_ROOT is required/u);
  assert.throws(() => validateVerifyRoot({}), /DOCKAIR_VERIFY_ROOT is required/u);
  assert.throws(() => validateVerifyRoot(fixture.env({ DOCKAIR_VERIFY_ROOT: "relative/root" })), /absolute/u);
  assert.throws(() => validateVerifyRoot(fixture.env({ DOCKAIR_VERIFY_ROOT: "/" })), /not a private fixture/u);
  assert.throws(() => validateVerifyRoot(fixture.env({ DOCKAIR_VERIFY_ROOT: plain })), /not a private fixture|fixture docker socket is missing/u);

  // Ordinary daemon or context.
  assert.throws(() => validateVerifyRoot(fixture.env({ DOCKER_HOST: "tcp://127.0.0.1:2375" })), /DOCKER_HOST is not this fixture/u);
  assert.throws(() => validateVerifyRoot(fixture.env({ DOCKER_HOST: "unix:///var/run/docker.sock" })), /DOCKER_HOST is not this fixture/u);
  assert.throws(() => validateVerifyRoot(fixture.env({ DOCKER_CONTEXT: "desktop-linux" })), /DOCKER_CONTEXT must be unset/u);
  assert.throws(() => validateVerifyRoot(fixture.env({ DOCKER_CONFIG: "/tmp/other-config" })), /DOCKER_CONFIG is not this fixture/u);
  assert.throws(() => validateVerifyRoot(fixture.env({ TMPDIR: "/tmp" })), /TMPDIR is not this fixture/u);

  // Socket and configuration shapes.
  const elsewhere = await mkdtemp(join(tmpdir(), "dockair-watch-socket-"));
  t.after(() => rm(elsewhere, { recursive: true, force: true }));
  const otherSocket = join(elsewhere, "docker.sock");
  const server = createSocketServer(() => {});
  await new Promise(resolvePromise => server.listen(otherSocket, resolvePromise));
  t.after(() => new Promise(resolvePromise => server.close(resolvePromise)));

  const linked = await fixtureRoot();
  t.after(() => linked.close());
  await rm(linked.socketPath);
  await symlink(otherSocket, linked.socketPath);
  assert.throws(() => validateVerifyRoot(linked.env()), /must not be a symbolic link/u, "a symlinked socket is refused");

  const fileSocket = await fixtureRoot();
  t.after(() => fileSocket.close());
  await rm(fileSocket.socketPath);
  await writeFile(fileSocket.socketPath, "");
  assert.throws(() => validateVerifyRoot(fileSocket.env()), /not a socket/u, "a regular file is not a docker socket");

  const linkedConfig = await fixtureRoot();
  t.after(() => linkedConfig.close());
  await rm(linkedConfig.dockerConfig, { recursive: true, force: true });
  await symlink(plain, linkedConfig.dockerConfig);
  assert.throws(() => validateVerifyRoot(linkedConfig.env()), /must not be a symbolic link/u, "a symlinked config dir is refused");

  const nested = await fixtureRoot();
  t.after(() => nested.close());
  await mkdir(join(nested.root, "nested"), { mode: 0o700 });
  assert.throws(
    () => validateVerifyRoot(nested.env({ DOCKAIR_VERIFY_ROOT: join(nested.root, "nested") })),
    /not a private fixture|is missing/u,
  );

  const publicRoot = await fixtureRoot();
  t.after(() => publicRoot.close());
  await chmod(publicRoot.root, 0o755);
  assert.throws(() => validateVerifyRoot(publicRoot.env()), /group or world accessible/u, "a shared root is refused");

  // fixture.json shape.
  const badKind = await fixtureRoot();
  t.after(() => badKind.close());
  await writeFile(join(badKind.root, "fixture.json"), `${JSON.stringify({ kind: "compose", dataDir: badKind.state })}\n`);
  assert.throws(() => validateVerifyRoot(badKind.env()), /not a compose-watch fixture/u);

  const badData = await fixtureRoot();
  t.after(() => badData.close());
  await writeFile(join(badData.root, "fixture.json"), `${JSON.stringify({ kind: "compose-watch", dataDir: "/tmp" })}\n`);
  assert.throws(() => validateVerifyRoot(badData.env()), /dataDir is not this fixture/u);

  const noFixture = await fixtureRoot();
  t.after(() => noFixture.close());
  await rm(join(noFixture.root, "fixture.json"));
  assert.throws(() => validateVerifyRoot(noFixture.env()), /fixture description is missing/u);

  const brokenFixture = await fixtureRoot();
  t.after(() => brokenFixture.close());
  await writeFile(join(brokenFixture.root, "fixture.json"), "{not json");
  assert.throws(() => validateVerifyRoot(brokenFixture.env()), /not valid JSON/u);

  assert.deepEqual((await readdir(fixture.root)).sort(), before, "rejections must not mutate the fixture root");
});

test("the status gate requires the fixture state directory and a ready runtime", async t => {
  const lying = await fixtureRoot({ status: state => ({ runtime: "ready", dataDir: `${state}-other` }) });
  t.after(() => lying.close());
  await assert.rejects(assertDockairStatus(validateVerifyRoot(lying.env()), { timeoutMs: 5_000 }), /dataDir is not the fixture state directory/u);

  const unavailable = await fixtureRoot({ status: state => ({ runtime: "unavailable", dataDir: state }) });
  t.after(() => unavailable.close());
  await assert.rejects(assertDockairStatus(validateVerifyRoot(unavailable.env()), { timeoutMs: 5_000 }), /runtime is not ready/u);

  const notReady = await fixtureRoot({ status: state => ({ dataDir: state }) });
  t.after(() => notReady.close());
  await assert.rejects(assertDockairStatus(validateVerifyRoot(notReady.env()), { timeoutMs: 5_000 }), /runtime is not ready/u);

  await assert.rejects(assertDockairStatus(null), /validated fixture is required/u);

  const controller = new AbortController();
  const good = await fixtureRoot();
  t.after(() => good.close());
  controller.abort("SIGTERM");
  await assert.rejects(assertDockairStatus(validateVerifyRoot(good.env()), { signal: controller.signal }), error => error.name === "AbortError");
});

test("a caller cannot name the project or pass positional arguments", async () => {
  // Runs before main(), so no fixture, socket or docker is needed here.
  const child = spawn(node, [verifier, "caller-chosen-project"], { stdio: ["ignore", "pipe", "pipe"] });
  let output = "";
  for (const stream of [child.stdout, child.stderr]) {
    stream.setEncoding("utf8");
    stream.on("data", chunk => {
      if (output.length < 4 * 1024) output += chunk;
    });
  }
  const code = await new Promise(resolvePromise => child.once("close", resolvePromise));
  assert.equal(code, 2, output);
  assert.match(output, /refusing positional arguments/u);
  assert.match(output, /mints its own project name/u);
});

test("the verifier refuses a mismatched daemon before running any docker command", async t => {
  const fixture = await fixtureRoot({ status: state => ({ runtime: "ready", dataDir: `${state}-elsewhere` }) });
  const fake = await fakeDocker(`
    require('node:fs').appendFileSync(process.env.FAKE_LOG, 'invoked\\n');
    process.exit(0);
  `);
  const log = join(fake.directory, "invocations.log");
  t.after(async () => {
    await fixture.close();
    await rm(fake.directory, { recursive: true, force: true });
  });
  const run = runVerifier(fixture.env({ PATH: fake.env.PATH, FAKE_LOG: log }));
  const { code } = await run.exit;
  assert.equal(code, 1, run.output());
  assert.equal(existsSync(log), false, "no docker command may run before the fixture and status gates pass");
  assert.deepEqual(await readdir(fixture.tmp), [], "no workdir may be created before the gates pass");
  assert.match(run.output(), /\[compose-watch\] (fixture|status) failed/u);
});

test("failed cleanup verification is not reported as an empty project", async t => {
  const fixture = await fixtureRoot();
  const fake = await fakeDocker(`
    const args = process.argv.slice(2).join(' ');
    if (args.includes(' up')) process.exit(3);
    if (args.includes(' ps')) process.exit(7);
    process.exit(0);
  `);
  t.after(async () => {
    await fixture.close();
    await rm(fake.directory, { recursive: true, force: true });
  });
  const run = runVerifier(fixture.env({ PATH: fake.env.PATH }));
  const { code } = await run.exit;
  assert.equal(code, 1);
  assert.match(run.output(), /cleanup failed: compose ps cleanup verification failed \(exit code=7 signal=none\)/u);
});

test("SIGINT during up reaps the child before teardown and never skips cleanup", async t => {
  const fixture = await fixtureRoot();
  const fake = await fakeDocker(`
    const fs = require('node:fs');
    const log = process.env.FAKE_LOG;
    const args = process.argv.slice(2).join(' ');
    if (args.includes(' up')) {
      // Install the handler before publishing the pid: the test signals as soon
      // as the pid file appears and must not race the handler registration.
      process.on('SIGTERM', () => { fs.appendFileSync(log, 'up-term\\n'); process.exit(0); });
      fs.appendFileSync(log, 'start:up\\n');
      fs.writeFileSync(process.env.FAKE_PID_FILE, String(process.pid));
      process.stderr.write(${JSON.stringify(`${secretMarker}\n`)});
      setInterval(() => {}, 1000);
    } else if (args.includes(' down')) {
      fs.appendFileSync(log, 'start:down\\n');
      process.exit(0);
    } else {
      process.exit(0);
    }
  `);
  const log = join(fake.directory, "calls.log");
  const pidFile = join(fake.directory, "up.pid");
  t.after(async () => {
    await fixture.close();
    await rm(fake.directory, { recursive: true, force: true });
  });
  const run = runVerifier(fixture.env({ PATH: fake.env.PATH, FAKE_LOG: log, FAKE_PID_FILE: pidFile }));
  await waitFor(() => existsSync(pidFile), { timeoutMs: 10_000, intervalMs: 20, label: "fake up to start" });
  const upPid = Number((await readFile(pidFile, "utf8")).trim());
  run.child.kill("SIGINT");
  const { code } = await run.exit;
  assert.equal(code, 130, run.output());

  const calls = (await readFile(log, "utf8")).trim().split("\n");
  assert.ok(calls.includes("up-term"), `the active up child must be terminated: ${calls.join(", ")}`);
  assert.ok(calls.includes("start:down"), "teardown must still run after a signal");
  assert.ok(calls.indexOf("up-term") < calls.indexOf("start:down"), "up must be reaped before down starts");
  assert.equal(alive(upPid), false, "no up child may survive the verifier");
  assert.deepEqual(await readdir(fixture.tmp), [], "the owned workdir must be removed");
  assert.doesNotMatch(run.output(), /leaked-value/u, "child stderr must never be printed");
  assert.match(run.output(), /\[compose-watch\] aborted during up/u);
}, 30_000);

test("SIGINT during watch reaps the watcher before the single teardown", async t => {
  const fixture = await fixtureRoot();
  // A canned guest page so the boot stage passes and the pipeline reaches the
  // watch stage, where the initial-sync wait keeps the watcher alive.
  // Keep-alive is disabled so closing this server never waits on a pooled
  // connection held by the verifier's fetch.
  const guest = createHttpServer({ keepAlive: false }, (request, response) => {
    if (request.url !== "/") {
      response.writeHead(404);
      response.end();
      return;
    }
    response.writeHead(200, { "content-type": "application/json" });
    response.end(JSON.stringify({
      boot: "boot-1",
      pid: 1,
      events: 0,
      content: {},
      config: { present: false },
      inotify: true,
      recursive: false,
      watchRoot: "/tmp/app",
    }));
  });
  await new Promise(resolvePromise => guest.listen(0, "127.0.0.1", resolvePromise));
  t.after(async () => {
    guest.closeAllConnections();
    await new Promise(resolvePromise => guest.close(resolvePromise));
  });
  const fake = await fakeDocker(`
    const fs = require('node:fs');
    const log = process.env.FAKE_LOG;
    const args = process.argv.slice(2).join(' ');
    if (args.includes(' watch')) {
      process.on('SIGTERM', () => { fs.appendFileSync(log, 'watch-term\\n'); process.exit(0); });
      fs.appendFileSync(log, 'start:watch\\n');
      fs.writeFileSync(process.env.FAKE_PID_FILE, String(process.pid));
      process.stderr.write(${JSON.stringify(`${secretMarker}\n`)});
      setInterval(() => {}, 1000);
    } else if (args.includes(' port')) {
      process.stdout.write('127.0.0.1:' + process.env.FAKE_PORT + '\\n');
    } else if (args.includes(' down')) {
      fs.appendFileSync(log, 'start:down\\n');
      process.exit(0);
    } else {
      process.exit(0);
    }
  `);
  const log = join(fake.directory, "calls.log");
  const pidFile = join(fake.directory, "watch.pid");
  t.after(async () => {
    await fixture.close();
    await rm(fake.directory, { recursive: true, force: true });
  });
  const run = runVerifier(
    fixture.env({
      PATH: fake.env.PATH,
      FAKE_LOG: log,
      FAKE_PID_FILE: pidFile,
      FAKE_PORT: String(guest.address().port),
    }),
  );
  await waitFor(() => existsSync(pidFile), { timeoutMs: 10_000, intervalMs: 20, label: "fake watch to start" });
  const watchPid = Number((await readFile(pidFile, "utf8")).trim());
  const signalled = Date.now();
  run.child.kill("SIGINT");
  const { code } = await run.exit;
  assert.equal(code, 130, run.output());
  assert.ok(
    Date.now() - signalled < 5_000,
    "an aborted run must exit promptly: a live teardown timer would delay it by the grace period",
  );

  const calls = (await readFile(log, "utf8")).trim().split("\n");
  assert.ok(calls.includes("watch-term"), `the active watch child must be terminated: ${calls.join(", ")}`);
  assert.equal(calls.filter(call => call === "start:down").length, 1, "teardown must run exactly once");
  assert.ok(calls.indexOf("watch-term") < calls.indexOf("start:down"), "the watcher must be reaped before down starts");
  assert.equal(alive(watchPid), false, "no watch child may survive the verifier");
  assert.match(run.output(), /reaped the owned watch process/u, "the reap must be reported for the watcher too");
  assert.deepEqual(await readdir(fixture.tmp), [], "the owned workdir must be removed");
  assert.doesNotMatch(run.output(), /leaked-value/u, "child stderr must never be printed");
  assert.match(run.output(), /\[compose-watch\] aborted during (watch|initial sync)/u);
}, 30_000);

test("a docker spawn failure still tears the owned workdir down", async t => {
  const fixture = await fixtureRoot();
  const empty = await mkdtemp(join(tmpdir(), "dockair-watch-empty-"));
  t.after(async () => {
    await fixture.close();
    await rm(empty, { recursive: true, force: true });
  });
  const run = runVerifier(fixture.env({ PATH: empty }));
  const { code } = await run.exit;
  assert.equal(code, 1, run.output());
  assert.match(run.output(), /\[compose-watch\] config failed: docker (child process failed to start|could not be started)/u);
  assert.deepEqual(await readdir(fixture.tmp), [], "the owned workdir must be removed after a spawn failure");
}, 20_000);

test("the example compose file keeps the build-free bridge contract", async () => {
  const compose = await readFile(join(example, "compose.yaml"), "utf8");
  assert.match(compose, /^ {4}image: python:3\.12-alpine$/mu);
  assert.match(compose, /^ {4}pull_policy: never$/mu);
  assert.doesNotMatch(compose, /^\s*build:/mu, "the example must not build");
  assert.match(compose, /^ {4}network_mode: bridge$/mu);
  assert.match(compose, /^ {4}cpus: 1$/mu);
  assert.match(compose, /^ {4}mem_limit: 256m$/mu);
  assert.match(compose, /^ {4}user: "1000:1000"$/mu, "the example must default to an unprivileged user");
  assert.match(compose, /^ {4}working_dir: \/tmp$/mu, "the working directory must be one the unprivileged user owns");
  assert.match(compose, /^ {4}command: \["sh", "-c", "mkdir -p \/tmp\/app\/nested \/tmp\/config && exec python3 \/bootstrap\/app\.py"\]$/mu);
  assert.match(compose, /"127\.0\.0\.1::8090"/u);
  assert.match(compose, /^ {6}- \.\/bootstrap:\/bootstrap:ro$/mu, "the application source must be a read-only bind mount");
  assert.match(compose, /action: sync$/mu);
  assert.match(compose, /action: sync\+restart$/mu);
  assert.match(compose, /action: restart$/mu);
  assert.match(compose, /action: sync\+exec$/mu);
  assert.equal((compose.match(/initial_sync: true/gu) ?? []).length, 2, "both sync rules request an initial sync");
  assert.equal((compose.match(/- "\*\.ignored"/gu) ?? []).length, 2, "both sync rules ignore the ignored fixture");

  const watched = [...compose.matchAll(/^\s+path: (\S+)$/gmu)].map(match => match[1]);
  assert.deepEqual(watched, ["./watch/content", "./watch/config", "./watch/restart.txt", "./watch/hook.txt"]);
  const bind = /^\s+- (\.\/[^:]+):\/bootstrap:ro$/mu.exec(compose);
  assert.ok(bind, "the bootstrap bind mount must be present");
  assert.ok(!watched.some(path => path.startsWith(bind[1])), "the bind mount must sit outside every watched path");

  const targets = [...compose.matchAll(/^\s+target: (\S+)$/gmu)].map(match => match[1]);
  assert.deepEqual(targets, ["/tmp/app", "/tmp/config", "/tmp/app/hook.txt"], "watched targets must stay under the unprivileged user's /tmp");
  for (const target of targets) {
    assert.ok(!["/app", "/config", "/"].includes(target), `a root-owned target such as ${target} must not be used`);
  }
  assert.ok(existsSync(join(example, "watch", "content", "local.ignored")), "the ignored fixture file must exist");
  assert.ok(existsSync(join(example, "watch", "content", "nested", "inner.txt")), "the nested fixture file must exist");
});

test("the fixture app reports kernel events and never reads files per request", async () => {
  const app = await readFile(join(example, "bootstrap", "app.py"), "utf8");
  assert.match(app, /inotify_init1/u);
  assert.match(app, /inotify_add_watch/u);
  assert.match(app, /IN_CLOSE_WRITE/u);
  assert.match(app, /IN_MOVED_TO/u);
  assert.match(app, /"events": self\.events/u);
  assert.match(app, /"recursive": False/u, "the app must declare its single watch as non-recursive");
  assert.doesNotMatch(app, /^\s*import (flask|requests|watchdog)/mu, "the app must stay standard-library only");

  // The example proves kernel inotify for the watched root only. It must not
  // claim recursion, and it must not walk subdirectories: nested sync is proven
  // by guest file reads in the verifier instead.
  assert.equal((app.match(/inotify_add_watch\(/gu) ?? []).length, 1, "exactly one watch must be armed");
  assert.doesNotMatch(app, /os\.walk|recursive=True/u, "the example watcher must not pretend to be recursive");

  const handler = app.slice(app.indexOf("class Handler"), app.indexOf("\ndef main("));
  assert.ok(handler.length > 0, "the request handler must be found");
  assert.doesNotMatch(handler, /\bopen\(|read_text|read_bytes|listdir|read_content\(/u, "requests must serve the cached snapshot");
  assert.match(handler, /CACHE\.snapshot\(\)/u);
});
test("the fixture description may declare restart support but nothing else", async t => {
  const supported = await fixtureRoot({ restartSupported: true });
  t.after(() => supported.close());
  assert.equal(validateVerifyRoot(supported.env()).restartSupported, true);

  const explicitNo = await fixtureRoot({ restartSupported: false });
  t.after(() => explicitNo.close());
  assert.equal(validateVerifyRoot(explicitNo.env()).restartSupported, false);

  const wrongType = await fixtureRoot({ restartSupported: "yes" });
  t.after(() => wrongType.close());
  assert.throws(() => validateVerifyRoot(wrongType.env()), /restartSupported marker is not a boolean/u);
});

test("the recovery handshake accepts only a fixed identifier shape", () => {
  const id = controlId();
  assert.match(id, /^[0-9a-f]{32}$/u);
  assert.notEqual(controlId(), id, "every handshake must be correlated by its own identifier");
  assert.equal(assertControlId(id), id);
  for (const rejected of [
    "",
    id.toUpperCase(),
    id.slice(0, 31),
    `${id}0`,
    "z".repeat(32),
    `${id.slice(0, 31)}/`,
    null,
    undefined,
    42,
    "../restart-request.json",
  ]) {
    assert.throws(() => assertControlId(rejected), /control identifier/, JSON.stringify(rejected));
  }
});

test("the handshake writes only a token into the fixture root", async t => {
  const fixture = await fixtureRoot({ restartSupported: true });
  t.after(() => fixture.close());
  const descriptor = validateVerifyRoot(fixture.env());
  const id = controlId();
  const before = (await readdir(fixture.root)).sort();
  writeControlRequest(descriptor, id);
  assert.deepEqual((await readdir(fixture.root)).sort(), [...before, RESTART_REQUEST_FILE].sort(), "only one file may appear");
  const request = JSON.parse(await readFile(join(fixture.root, RESTART_REQUEST_FILE), "utf8"));
  assert.deepEqual(Object.keys(request).sort(), ["action", "kind", "token"], "a request may carry only a token");
  assert.equal(request.kind, "dockair-watch-control");
  assert.equal(request.action, "restart-gateway");
  assert.equal(request.token, id);
  for (const forbidden of ["command", "path", "url", "socket", "callback", "argv", "shell"]) {
    assert.ok(!JSON.stringify(request).includes(forbidden), `a request must not carry ${forbidden}`);
  }
  const mode = (await stat(join(fixture.root, RESTART_REQUEST_FILE))).mode & 0o777;
  assert.equal(mode, 0o600, "the request file must be private");
  removeControlFiles(descriptor);
  assert.deepEqual((await readdir(fixture.root)).sort(), before, "both handshake files must be removable");
});

test("the handshake completes only with a matching ack and cleans up", async t => {
  const fixture = await fixtureRoot({ restartSupported: true });
  t.after(() => fixture.close());
  const descriptor = validateVerifyRoot(fixture.env());
  const id = controlId();

  // A stand-in for the native fixture: it answers the request it is allowed to
  // see, then stops. It never receives a command, a path or a callback.
  const standin = (async () => {
    await waitFor(() => existsSync(join(fixture.root, RESTART_REQUEST_FILE)), {
      timeoutMs: 10_000,
      intervalMs: 25,
      label: "the handshake request",
    });
    const request = JSON.parse(await readFile(join(fixture.root, RESTART_REQUEST_FILE), "utf8"));
    assert.equal(request.token, id);
    const temporary = `${join(fixture.root, RESTART_RESPONSE_FILE)}.tmp`;
    await writeFile(temporary, `${JSON.stringify({ token: request.token, ready: true, restarts: 1 })}\n`, { mode: 0o600 });
    await rename(temporary, join(fixture.root, RESTART_RESPONSE_FILE));
  })();
  const result = await requestGatewayRestart(descriptor, { id, timeoutMs: 10_000 });
  await standin;
  assert.deepEqual(result, { ready: true, restarts: 1 });
  assert.equal(existsSync(join(fixture.root, RESTART_REQUEST_FILE)), false, "the request must be removed");
  assert.equal(existsSync(join(fixture.root, RESTART_RESPONSE_FILE)), false, "the ack must be removed");
});

test("a handshake failure is reported and still cleans up", async t => {
  const fixture = await fixtureRoot({ restartSupported: true });
  t.after(() => fixture.close());
  const descriptor = validateVerifyRoot(fixture.env());

  // No marker at all: recovery is not offered, so it is never attempted.
  const plain = await fixtureRoot();
  t.after(() => plain.close());
  await assert.rejects(
    requestGatewayRestart(validateVerifyRoot(plain.env()), { timeoutMs: 200 }),
    /does not declare restartSupported/u,
  );

  const id = controlId();
  const respond = body =>
    writeFile(join(fixture.root, RESTART_RESPONSE_FILE), typeof body === "string" ? body : `${JSON.stringify(body)}\n`);
  const waitTimeoutMs = 500;

  // A mismatched identifier must never be accepted as an ack.
  writeControlRequest(descriptor, id);
  await respond({ token: controlId(), ready: true });
  await assert.rejects(
    awaitControlResponse(descriptor, id, { timeoutMs: waitTimeoutMs, intervalMs: 25 }),
    /identifier does not match/u,
  );
  removeControlFiles(descriptor);

  // The fixture may also refuse to report readiness.
  writeControlRequest(descriptor, id);
  await respond({ token: id, ready: false });
  await assert.rejects(
    awaitControlResponse(descriptor, id, { timeoutMs: waitTimeoutMs, intervalMs: 25 }),
    /did not become ready/u,
  );
  removeControlFiles(descriptor);

  writeControlRequest(descriptor, id);
  await respond("{not json");
  await assert.rejects(
    awaitControlResponse(descriptor, id, { timeoutMs: waitTimeoutMs, intervalMs: 25 }),
    /not valid JSON/u,
  );
  removeControlFiles(descriptor);

  writeControlRequest(descriptor, id);
  await writeFile(join(fixture.root, RESTART_RESPONSE_FILE), "x".repeat(8 * 1024));
  await assert.rejects(awaitControlResponse(descriptor, id, { timeoutMs: waitTimeoutMs, intervalMs: 25 }), /too large/u);
  removeControlFiles(descriptor);

  // An ack that is not there at all is a bounded wait, never a hang.
  writeControlRequest(descriptor, id);
  const waited = Date.now();
  await assert.rejects(awaitControlResponse(descriptor, id, { timeoutMs: 200, intervalMs: 25 }), /timed out after 200ms/u);
  assert.ok(Date.now() - waited < 5_000, "the ack wait must stay inside its timeout");
  removeControlFiles(descriptor);

  const linked = await fixtureRoot({ restartSupported: true });
  t.after(() => linked.close());
  const linkedDescriptor = validateVerifyRoot(linked.env());
  writeControlRequest(linkedDescriptor, id);
  const elsewhere = join(fixture.tmp, "elsewhere.json");
  await writeFile(elsewhere, `${JSON.stringify({ token: id, ready: true })}\n`);
  await symlink(elsewhere, join(linked.root, RESTART_RESPONSE_FILE));
  await assert.rejects(
    awaitControlResponse(linkedDescriptor, id, { timeoutMs: waitTimeoutMs, intervalMs: 25 }),
    /must not be a symbolic link/u,
  );
});

test("an aborted handshake removes its own files and rejects promptly", async t => {
  const fixture = await fixtureRoot({ restartSupported: true });
  t.after(() => fixture.close());
  const descriptor = validateVerifyRoot(fixture.env());
  const controller = new AbortController();
  controller.abort("SIGINT");
  const started = Date.now();
  await assert.rejects(
    requestGatewayRestart(descriptor, { timeoutMs: 60_000, signal: controller.signal }),
    error => error.name === "AbortError",
  );
  assert.ok(Date.now() - started < 2_000, "an aborted handshake must not wait for its timeout");
  assert.equal(existsSync(join(fixture.root, RESTART_REQUEST_FILE)), false);
  assert.equal(existsSync(join(fixture.root, RESTART_RESPONSE_FILE)), false);
});

test("an unexpected early watch exit aborts within seconds instead of waiting for the sync timeout", async t => {
  const fixture = await fixtureRoot();
  const guest = createHttpServer({ keepAlive: false }, (request, response) => {
    if (request.url !== "/") {
      response.writeHead(404);
      response.end();
      return;
    }
    response.writeHead(200, { "content-type": "application/json" });
    response.end(JSON.stringify({
      boot: "boot-1",
      pid: 1,
      events: 0,
      content: {},
      config: { present: false },
      inotify: true,
      recursive: false,
      watchRoot: "/tmp/app",
    }));
  });
  await new Promise(resolvePromise => guest.listen(0, "127.0.0.1", resolvePromise));
  t.after(async () => {
    guest.closeAllConnections();
    await new Promise(resolvePromise => guest.close(resolvePromise));
  });
  const fake = await fakeDocker(`
    const fs = require('node:fs');
    const log = process.env.FAKE_LOG;
    const args = process.argv.slice(2).join(' ');
    if (args.includes(' watch')) {
      fs.appendFileSync(log, 'start:watch\\n');
      process.stderr.write(${JSON.stringify(`Error response from daemon: PAX archive copyUIDGID ${secretMarker}\n`)});
      process.exit(1);
    } else if (args.includes(' port')) {
      process.stdout.write('127.0.0.1:' + process.env.FAKE_PORT + '\\n');
    } else if (args.includes(' down')) {
      fs.appendFileSync(log, 'start:down\\n');
      process.exit(0);
    } else {
      process.exit(0);
    }
  `);
  const log = join(fake.directory, "calls.log");
  t.after(async () => {
    await fixture.close();
    await rm(fake.directory, { recursive: true, force: true });
  });
  const started = Date.now();
  const run = runVerifier(
    fixture.env({
      PATH: fake.env.PATH,
      FAKE_LOG: log,
      FAKE_PORT: String(guest.address().port),
    }),
  );
  const { code } = await run.exit;
  const elapsed = Date.now() - started;
  assert.equal(code, 1, run.output());
  assert.ok(elapsed < 20_000, `an early watch exit must fail fast, took ${elapsed}ms`);
  assert.match(
    run.output(),
    /the owned watch process exited before verification completed \(exit code=1 signal=none\)/u,
    "the close must be reported with static exit metadata",
  );
  assert.doesNotMatch(run.output(), /\[DBG-watch\]/u, "no debug keyword probe may remain");
  assert.doesNotMatch(run.output(), /hints=/u, "captured watch output must never be probed or printed");
  assert.doesNotMatch(run.output(), /leaked-value|copyUIDGID|PAX|archive/u, "child output must never be printed");

  const calls = (await readFile(log, "utf8")).trim().split("\n");
  assert.ok(calls.includes("start:down"), "teardown must still run after an early watch exit");
  assert.deepEqual(await readdir(fixture.tmp), [], "the owned workdir must be removed");
}, 40_000);

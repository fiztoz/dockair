// Dependency-free helpers behind examples/compose-watch/verify.mjs, also used
// by examples/compose-stack/verify.mjs. The defaults describe the Watch
// verifier; the stack verifier passes its own workdir prefix, project prefix
// and fixture kind.
//
// Everything here is exported so scripts/tests/compose-watch.test.mjs can cover
// the private fixture gate, argument scoping, bounded output, timeouts,
// child-process cancellation and failure cleanup offline, without a Docker
// daemon, a socket fixture or a package install.

import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { cpSync, existsSync, lstatSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { request as httpRequest } from "node:http";
import { tmpdir } from "node:os";
import { basename, isAbsolute, join, resolve, sep } from "node:path";

// A private copy of the example lives in a fresh directory with this prefix.
// Cleanup only ever removes such an owned directory.
export const WORKDIR_PREFIX = "dockair-compose-watch-";
// Any other verifier prefix must have the same owned shape.
const WORKDIR_PREFIX_PATTERN = /^dockair-[a-z0-9]+(-[a-z0-9]+)*-$/;

// Unique Compose projects only, so `down --volumes` can never touch a project
// this verifier did not create.
const PROJECT_PATTERN = /^dockair-[a-z0-9]+(-[a-z0-9]+)*$/;
const PROJECT_MAX_LENGTH = 63;
const PROJECT_PREFIX = "dockair-watch";

// Entries copied into the private workdir. The verifier's own sources and the
// README are not part of the fixture and never enter the container.
export const EXAMPLE_ENTRIES = ["compose.yaml", "bootstrap", "watch"];

// Shape of the native gateway fixture this verifier is allowed to target.
export const FIXTURE_KIND = "compose-watch";
const FIXTURE_FILE = "fixture.json";
const SOCKET_NAME = "docker.sock";
const CONFIG_NAME = "docker-config";
const TMP_NAME = "tmp";
const STATE_NAME = "state";
const FIXTURE_MAX_BYTES = 8 * 1024;
const STATUS_MAX_BYTES = 64 * 1024;

// Compose flags that reach beyond this project, build, pull, or prune shared
// state. The verifier must never pass them.
const FORBIDDEN_FLAGS = [
  "--context",
  "--build",
  "--pull",
  "--prune",
  "--rmi",
  "--all",
  "--parallel",
  "--profile",
];

// Compose subcommands that mutate shared or global state.
const FORBIDDEN_SUBCOMMANDS = ["system", "builder", "buildx", "context", "image", "volume", "network"];

// Docker client configuration is owned by the native gateway fixture. The
// verifier only validates it and must never rewrite it.
const INHERITED_ONLY = ["DOCKER_CONFIG", "DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_TLS_VERIFY", "DOCKER_CERT_PATH"];

const SECRET_KEY = /(PASSWORD|PASSWD|TOKEN|SECRET|CREDENTIAL|APIKEY|API_KEY|AUTH)/i;

/**
 * An error whose message is a verifier-authored constant and therefore safe to
 * print. Anything else is reported by name only: child output, URLs, status
 * bodies and raw upstream messages are never echoed, because no generic mask
 * can make arbitrary text safe.
 */
export class StageError extends Error {
  constructor(stage, detail) {
    super(String(detail));
    this.name = "StageError";
    this.stage = typeof stage === "string" && stage.length > 0 ? stage : "verify";
    this.safe = true;
  }
}

export function fail(stage, detail) {
  return new StageError(stage, detail);
}

/** Static, printable reason for any error value. Safe by construction. */
export function safeReason(error) {
  if (error !== null && typeof error === "object" && error.safe === true && typeof error.message === "string") {
    return error.message.length <= 400 ? error.message : "error detail withheld";
  }
  // An assertion with an operator-supplied message carries only that message;
  // a generated assertion diff can embed guest JSON and is withheld.
  if (
    error !== null &&
    typeof error === "object" &&
    error.name === "AssertionError" &&
    error.generatedMessage === false &&
    typeof error.message === "string" &&
    error.message.length <= 200
  ) {
    return error.message;
  }
  const name = error !== null && typeof error === "object" && typeof error.name === "string" ? error.name : "Error";
  return `${/^[A-Za-z]{1,32}$/u.test(name) ? name : "Error"} (details withheld)`;
}

export function assertProject(project) {
  if (typeof project !== "string" || project.length === 0) throw new TypeError("project name is required");
  if (project.length > PROJECT_MAX_LENGTH) throw new Error(`project name is longer than ${PROJECT_MAX_LENGTH} characters`);
  if (!PROJECT_PATTERN.test(project)) throw new Error(`project name "${project}" is not an owned dockair-* project`);
  return project;
}

/** A project name this verifier minted itself; no caller may choose one. */
export function uniqueProject(prefix = PROJECT_PREFIX) {
  if (typeof prefix !== "string" || !PROJECT_PATTERN.test(prefix)) {
    throw new Error(`project prefix "${prefix}" is not an owned dockair-* prefix`);
  }
  return assertProject(`${prefix}-${randomBytes(5).toString("hex")}`);
}

/**
 * Build a `docker compose` argument vector that is always project- and
 * file-scoped, and reject anything that could build, pull, prune or address
 * global Docker state.
 */
export function composeArgs(project, file, args = []) {
  assertProject(project);
  if (typeof file !== "string" || file.length === 0) throw new TypeError("compose file path is required");
  if (!Array.isArray(args)) throw new TypeError("compose arguments must be an array");
  const subcommand = args[0];
  if (typeof subcommand !== "string" || subcommand.length === 0) throw new TypeError("compose subcommand is required");
  if (FORBIDDEN_SUBCOMMANDS.includes(subcommand)) throw new Error(`refusing global compose subcommand "${subcommand}"`);
  for (const arg of args) {
    if (typeof arg !== "string" || arg.length === 0) throw new TypeError("compose arguments must be non-empty strings");
    const flag = arg.split("=", 1)[0];
    if (FORBIDDEN_FLAGS.includes(flag)) throw new Error(`refusing compose flag "${flag}"`);
  }
  return ["compose", "--ansi", "never", "-p", project, "-f", file, ...args];
}

/** Teardown for this project only: no image, build-cache or global cleanup. */
export function cleanupArgs(project, file, args = []) {
  return composeArgs(project, file, ["down", "--timeout", "1", "--volumes", ...args]);
}

/**
 * Trailing bounded capture of a child stream. `text()` is internal diagnostic
 * material: it is never printed, because arbitrary child output can carry
 * secrets that no regular expression can reliably remove.
 */
export class BoundedLog {
  #limit;
  #chunks = [];
  #size = 0;
  #dropped = 0;

  constructor(limit = 16 * 1024) {
    if (!Number.isInteger(limit) || limit <= 0) throw new TypeError("log limit must be a positive integer");
    this.#limit = limit;
  }

  push(chunk) {
    const text = String(chunk);
    if (text.length === 0) return this;
    this.#chunks.push(text);
    this.#size += text.length;
    while (this.#size > this.#limit && this.#chunks.length > 1) {
      const removed = this.#chunks.shift();
      this.#size -= removed.length;
      this.#dropped += removed.length;
    }
    if (this.#size > this.#limit) {
      const drop = this.#size - this.#limit;
      this.#chunks[0] = this.#chunks[0].slice(drop);
      this.#size -= drop;
      this.#dropped += drop;
    }
    return this;
  }

  get size() {
    return this.#size;
  }

  get dropped() {
    return this.#dropped;
  }

  /** Raw captured text for internal parsing only. Never print it. */
  text() {
    return this.#chunks.join("");
  }
}

/** Static exit metadata for a child result: no output, no arguments. */
export function describeExit(result) {
  if (result === null || typeof result !== "object") return "no result";
  const code = result.code === null || result.code === undefined ? "none" : String(result.code).slice(0, 8);
  const signal = result.signal === null || result.signal === undefined ? "none" : String(result.signal).slice(0, 16);
  return `exit code=${code} signal=${signal}${result.timedOut === true ? " timed out" : ""}`;
}

/**
 * Copy the environment for child processes. Docker client configuration is the
 * fixture's, is validated by `validateVerifyRoot`, and is never rewritten here.
 */
export function inheritedEnv(overrides = {}) {
  for (const key of Object.keys(overrides)) {
    if (INHERITED_ONLY.includes(key)) {
      throw new Error(`refusing to override ${key}; it must be inherited from the native gateway fixture`);
    }
    if (SECRET_KEY.test(key) && overrides[key] !== undefined) {
      throw new Error(`refusing to pass secret-shaped variable ${key}`);
    }
  }
  return { ...process.env, DOCKER_CLI_HINTS: "false", ...overrides };
}

/** Report only which isolated inputs exist, never their values. */
export function describeEnvironment(env) {
  return INHERITED_ONLY.map(key => `${key}=${env[key] === undefined ? "unset" : "inherited"}`).join(" ");
}

export function parsePort(output) {
  const text = String(output).trim();
  const match = /^127\.0\.0\.1:(\d{1,5})$/u.exec(text);
  if (!match) throw new Error(`unexpected published address ${JSON.stringify(text)}, expected 127.0.0.1:PORT`);
  const port = Number(match[1]);
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error(`published port ${match[1]} is out of range`);
  return port;
}

export function abortError(signal) {
  const reason = signal?.reason;
  const token = typeof reason === "string" && /^[A-Za-z0-9_.:-]{1,64}$/u.test(reason) ? `: ${reason}` : "";
  const error = new Error(`aborted${token}`);
  error.name = "AbortError";
  error.safe = true;
  return error;
}

export function delay(ms, signal) {
  return new Promise((resolvePromise, reject) => {
    if (signal?.aborted) {
      reject(abortError(signal));
      return;
    }
    const timer = setTimeout(() => {
      signal?.removeEventListener("abort", onAbort);
      resolvePromise();
    }, ms);
    function onAbort() {
      clearTimeout(timer);
      reject(abortError(signal));
    }
    signal?.addEventListener("abort", onAbort, { once: true });
  });
}

/** Poll `check` until it returns truthy, or fail with a safe diagnostic. */
export async function waitFor(check, { timeoutMs = 60_000, intervalMs = 250, signal, label = "condition" } = {}) {
  if (typeof check !== "function") throw new TypeError("check must be a function");
  const deadline = Date.now() + timeoutMs;
  let lastError;
  for (;;) {
    if (signal?.aborted) throw abortError(signal);
    try {
      if (await check()) return;
      lastError = undefined;
    } catch (error) {
      if (signal?.aborted) throw abortError(signal);
      // A check that was itself cancelled must not be retried until the
      // deadline: that would turn a prompt teardown into a long spin.
      if (error !== null && typeof error === "object" && error.name === "AbortError") throw error;
      lastError = error;
    }
    if (Date.now() >= deadline) {
      const suffix = lastError ? ` (last error: ${safeReason(lastError)})` : "";
      throw fail("wait", `timed out after ${timeoutMs}ms waiting for ${label}${suffix}`);
    }
    await delay(Math.min(intervalMs, Math.max(0, deadline - Date.now())), signal);
  }
}

/**
 * Run one bounded child process and resolve with its captured result. A
 * timeout sends SIGTERM, escalates to SIGKILL, and always reaps the child
 * before resolving. An abort does the same and then rejects, so no caller can
 * start a later stage while this child is still running.
 */
export function runDocker(args, { env = inheritedEnv(), cwd, timeoutMs = 240_000, logLimit = 64 * 1024, killGraceMs = 5_000, signal } = {}) {
  if (!Array.isArray(args) || args.length === 0) throw new TypeError("docker arguments are required");
  return new Promise((resolvePromise, reject) => {
    if (signal?.aborted) {
      reject(abortError(signal));
      return;
    }
    let child;
    try {
      child = spawn("docker", args, { cwd, env, stdio: ["ignore", "pipe", "pipe"] });
    } catch {
      reject(fail("spawn", "docker could not be started"));
      return;
    }
    const stdout = new BoundedLog(logLimit);
    const stderr = new BoundedLog(logLimit);
    child.stdout.setEncoding("utf8");
    child.stderr.setEncoding("utf8");
    child.stdout.on("data", chunk => stdout.push(chunk));
    child.stderr.on("data", chunk => stderr.push(chunk));

    let timedOut = false;
    let abandoned = false;
    let aborted = false;
    let settled = false;
    let killTimer;
    const timeout = setTimeout(() => interrupt("timeout"), timeoutMs);
    const onAbort = () => {
      aborted = true;
      interrupt("abort");
    };
    signal?.addEventListener("abort", onAbort, { once: true });

    function interrupt(reason) {
      if (settled || abandoned) return;
      if (reason === "timeout") timedOut = true;
      if (child.exitCode !== null || child.signalCode !== null) return;
      child.kill("SIGTERM");
      killTimer = setTimeout(() => {
        if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
      }, killGraceMs);
    }

    function finish(result) {
      if (settled || abandoned) return;
      settled = true;
      clearTimeout(timeout);
      clearTimeout(killTimer);
      signal?.removeEventListener("abort", onAbort);
      if (aborted || signal?.aborted) reject(abortError(signal));
      else resolvePromise(result);
    }

    child.on("error", () => {
      abandoned = true;
      clearTimeout(timeout);
      clearTimeout(killTimer);
      signal?.removeEventListener("abort", onAbort);
      reject(fail("spawn", "docker child process failed to start"));
    });
    child.on("close", (code, exitSignal) =>
      finish({
        code: code ?? null,
        signal: exitSignal ?? null,
        timedOut,
        stdout: stdout.text(),
        stderr: stderr.text(),
      }),
    );
  });
}

/**
 * Start `docker compose watch` as an owned child with bounded log capture. The
 * caller must await `terminateWatch` before any teardown command runs.
 */
export function spawnWatch(args, { env = inheritedEnv(), cwd, logLimit = 16 * 1024, executable = "docker" } = {}) {
  if (!Array.isArray(args) || args.length === 0) throw new TypeError("watch arguments are required");
  const child = spawn(executable, args, { cwd, env, stdio: ["ignore", "pipe", "pipe"] });
  const log = new BoundedLog(logLimit);
  for (const stream of [child.stdout, child.stderr]) {
    stream.setEncoding("utf8");
    stream.on("data", chunk => log.push(chunk));
  }
  const spawned = new Promise(resolvePromise => {
    child.once("spawn", () => resolvePromise(true));
    child.once("error", () => {
      log.push("watch process failed to start\n");
      resolvePromise(false);
    });
  });
  return { child, log, spawned };
}

/**
 * Terminate only the owned watch child and wait for it to be reaped. SIGTERM
 * first (Compose stops watching cleanly), SIGKILL if it ignores that. Bounded
 * by its own grace periods, never by the pipeline abort signal, so teardown
 * cannot be skipped.
 */
export async function terminateWatch(child, { graceMs = 10_000, killGraceMs = 10_000, signal = "SIGTERM" } = {}) {
  if (!child || typeof child.once !== "function") return { code: null, signal: null, escalated: false };
  // A child that never spawned has no pid, cannot be signalled and will not
  // emit another event, so it is already fully reaped.
  if (child.pid === undefined || child.exitCode !== null || child.signalCode !== null) {
    return { code: child.exitCode ?? null, signal: child.signalCode ?? null, escalated: false };
  }
  let closed = false;
  const exit = new Promise(resolvePromise => {
    child.once("close", (code, signal) => {
      resolvePromise({ code: code ?? null, signal: signal ?? null });
    });
  });
  /**
   * Await the close event, but never keep a grace timer alive after it wins:
   * a forgotten timer would delay process exit by the whole grace period.
   */
  async function closeOrGrace(ms) {
    let timer;
    const grace = new Promise(resolvePromise => {
      timer = setTimeout(() => resolvePromise(null), ms);
    });
    try {
      return await Promise.race([exit, grace]);
    } finally {
      clearTimeout(timer);
    }
  }
  child.kill(signal);
  const graceful = await closeOrGrace(graceMs);
  if (graceful) return { ...graceful, escalated: false };
  child.kill("SIGKILL");
  const forced = await closeOrGrace(killGraceMs);
  if (!forced) throw fail("teardown", "owned watch process did not exit after SIGKILL");
  return { ...forced, escalated: true };
}

function workdirPattern(prefix) {
  if (typeof prefix !== "string" || !WORKDIR_PREFIX_PATTERN.test(prefix)) {
    throw new Error(`workdir prefix "${prefix}" is not an owned dockair-*- prefix`);
  }
  // The prefix is restricted to [a-z0-9-], so it needs no escaping here.
  return new RegExp(`^${prefix}[A-Za-z0-9]{6,16}$`, "u");
}

/** A fresh private workdir; the only directory this verifier may delete. */
export function createWorkdir(base = tmpdir(), prefix = WORKDIR_PREFIX) {
  workdirPattern(prefix);
  const directory = mkdtempSync(join(base, prefix));
  assertRemovablePath(directory, base, prefix);
  return directory;
}

/**
 * Accept only a direct child of the given base directory named with this
 * verifier's own prefix. Any caller-supplied path outside that shape is
 * rejected instead of being deleted.
 */
export function assertRemovablePath(path, base = tmpdir(), prefix = WORKDIR_PREFIX) {
  const pattern = workdirPattern(prefix);
  if (typeof path !== "string" || path.length === 0) throw new TypeError("workdir path is required");
  if (path.includes("\0")) throw new Error("workdir path contains a NUL byte");
  const root = resolve(base);
  const target = resolve(path);
  if (target === root || target === resolve("/")) throw new Error(`refusing to remove ${target}: not an owned workdir`);
  if (!target.startsWith(root + sep)) throw new Error(`refusing to remove ${target}: outside ${root}`);
  const name = basename(target);
  if (!pattern.test(name) || target !== join(root, name)) {
    throw new Error(`refusing to remove ${target}: not an owned ${prefix}* workdir`);
  }
  return target;
}

export function removeWorkdir(path, base = tmpdir(), prefix = WORKDIR_PREFIX) {
  rmSync(assertRemovablePath(path, base, prefix), { recursive: true, force: true });
}

/** Copy only the fixture entries into the private workdir. */
export function copyExample(source, workdir, entries = EXAMPLE_ENTRIES, prefix = WORKDIR_PREFIX) {
  assertRemovablePath(workdir, tmpdir(), prefix);
  const copied = [];
  for (const entry of entries) {
    const from = join(source, entry);
    if (!existsSync(from)) throw new Error(`missing example entry ${from}`);
    cpSync(from, join(workdir, entry), { recursive: true });
    copied.push(entry);
  }
  return copied;
}

function lstatOrNull(path) {
  try {
    return lstatSync(path);
  } catch {
    return null;
  }
}

function assertDirectChild(root, path, what) {
  if (path !== join(root, basename(path))) throw fail("fixture", `${what} is not a direct child of DOCKAIR_VERIFY_ROOT`);
  const info = lstatOrNull(path);
  if (info === null) throw fail("fixture", `${what} is missing`);
  if (info.isSymbolicLink()) throw fail("fixture", `${what} must not be a symbolic link`);
  return info;
}

/**
 * Accidental-target guard: prove this process was pointed at a private,
 * same-user fixture root and nothing else, before any docker command runs. It
 * is not a security boundary against a malicious same-user caller.
 */
export function validateVerifyRoot(env = process.env, kind = FIXTURE_KIND) {
  const rootValue = env.DOCKAIR_VERIFY_ROOT;
  if (typeof rootValue !== "string" || rootValue.length === 0) {
    throw fail("fixture", "DOCKAIR_VERIFY_ROOT is required; an ordinary Docker daemon or context is not accepted");
  }
  if (!isAbsolute(rootValue)) throw fail("fixture", "DOCKAIR_VERIFY_ROOT must be an absolute path");
  const root = resolve(rootValue);
  const refusedRoots = new Set(["/", "/tmp", "/private/tmp", resolve(env.HOME ?? "/nonexistent")]);
  if (refusedRoots.has(root)) throw fail("fixture", "DOCKAIR_VERIFY_ROOT is not a private fixture directory");
  const rootInfo = lstatOrNull(root);
  if (rootInfo === null) throw fail("fixture", "DOCKAIR_VERIFY_ROOT does not exist");
  if (rootInfo.isSymbolicLink()) throw fail("fixture", "DOCKAIR_VERIFY_ROOT must not be a symbolic link");
  if (!rootInfo.isDirectory()) throw fail("fixture", "DOCKAIR_VERIFY_ROOT is not a directory");
  if (rootInfo.uid !== process.getuid()) throw fail("fixture", "DOCKAIR_VERIFY_ROOT is not owned by this user");
  if ((rootInfo.mode & 0o077) !== 0) throw fail("fixture", "DOCKAIR_VERIFY_ROOT must not be group or world accessible");

  const socket = join(root, SOCKET_NAME);
  const socketInfo = assertDirectChild(root, socket, "the fixture docker socket");
  if (!socketInfo.isSocket()) throw fail("fixture", "the fixture docker socket is not a socket");

  const dockerConfig = join(root, CONFIG_NAME);
  const configInfo = assertDirectChild(root, dockerConfig, "the fixture docker configuration");
  if (!configInfo.isDirectory()) throw fail("fixture", "the fixture docker configuration is not a directory");
  if ((configInfo.mode & 0o077) !== 0) throw fail("fixture", "the fixture docker configuration must be private");

  const tmp = join(root, TMP_NAME);
  const tmpInfo = assertDirectChild(root, tmp, "the fixture temporary directory");
  if (!tmpInfo.isDirectory()) throw fail("fixture", "the fixture temporary directory is not a directory");

  if (env.DOCKER_HOST !== `unix://${socket}`) {
    throw fail("fixture", "DOCKER_HOST is not this fixture's socket; a different daemon is not accepted");
  }
  if (env.DOCKER_CONFIG !== dockerConfig) {
    throw fail("fixture", "DOCKER_CONFIG is not this fixture's private docker configuration");
  }
  if (typeof env.TMPDIR !== "string" || resolve(env.TMPDIR) !== tmp) {
    throw fail("fixture", "TMPDIR is not this fixture's private temporary directory");
  }
  const context = env.DOCKER_CONTEXT;
  if (context !== undefined && context !== "" && context !== "default") {
    throw fail("fixture", "DOCKER_CONTEXT must be unset; a named docker context is not accepted");
  }

  const fixtureFile = join(root, FIXTURE_FILE);
  const fixtureInfo = assertDirectChild(root, fixtureFile, "the fixture description");
  if (!fixtureInfo.isFile()) throw fail("fixture", "the fixture description is not a regular file");
  if (fixtureInfo.size > FIXTURE_MAX_BYTES) throw fail("fixture", "the fixture description is too large");
  let fixture;
  try {
    fixture = JSON.parse(readFileSync(fixtureFile, "utf8"));
  } catch {
    throw fail("fixture", "the fixture description is not valid JSON");
  }
  if (fixture === null || typeof fixture !== "object" || Array.isArray(fixture)) {
    throw fail("fixture", "the fixture description is not an object");
  }
  if (fixture.kind !== kind) throw fail("fixture", `the fixture description is not a ${kind} fixture`);
  if (fixture.restartSupported !== undefined && typeof fixture.restartSupported !== "boolean") {
    throw fail("fixture", "the fixture restartSupported marker is not a boolean");
  }
  const dataDir = join(root, STATE_NAME);
  if (fixture.dataDir !== dataDir) throw fail("fixture", "the fixture dataDir is not this fixture's state directory");

  return Object.freeze({
    root,
    socket,
    dockerHost: `unix://${socket}`,
    dockerConfig,
    tmp,
    dataDir,
    kind,
    restartSupported: fixture.restartSupported === true,
  });
}

// --- test-only private gateway recovery handshake ----------------------------
//
// The verifier is not allowed to restart a daemon through the Docker API it
// targets, and DockAir exposes no production control endpoint for it. The
// native fixture therefore supervises its own private GatewayServer and watches
// two constant files in its own private root: the verifier writes a freshly
// minted correlated identifier as a request, and the fixture answers with that
// same identifier once a replacement gateway is listening on the same socket.
// Only fixed file names cross this boundary. Neither side may pass a command, a
// callback, an endpoint or a caller-chosen path, so this cannot become a
// remote-execution channel. The identifier is a correlation value, not a
// credential: it grants nothing and is never valid outside this run.

export const RESTART_REQUEST_FILE = "restart-request.json";
export const RESTART_RESPONSE_FILE = "restart-response.json";
const CONTROL_KIND = "dockair-watch-control";
const CONTROL_ACTION = "restart-gateway";
const CONTROL_ID = /^[0-9a-f]{32}$/u;
const CONTROL_MAX_BYTES = 4 * 1024;

/** A hash-based correlation identifier; sixteen random bytes, hex encoded. */
export function controlId() {
  return randomBytes(16).toString("hex");
}

export function assertControlId(id) {
  if (typeof id !== "string" || !CONTROL_ID.test(id)) {
    throw new TypeError("control identifier must be 32 lowercase hexadecimal characters");
  }
  return id;
}

function controlPath(fixture, name) {
  if (fixture === null || typeof fixture !== "object" || typeof fixture.root !== "string") {
    throw fail("recovery", "a validated fixture is required for the control handshake");
  }
  return join(fixture.root, name);
}

/** Remove only the two handshake files this verifier may have written. */
export function removeControlFiles(fixture) {
  for (const name of [RESTART_REQUEST_FILE, RESTART_RESPONSE_FILE]) {
    rmSync(controlPath(fixture, name), { force: true });
  }
}

/** Atomic request write: the fixture never observes a partially written file. */
export function writeControlRequest(fixture, id) {
  assertControlId(id);
  const path = controlPath(fixture, RESTART_REQUEST_FILE);
  const temporary = `${path}.${id}.tmp`;
  const body = `${JSON.stringify({ kind: CONTROL_KIND, action: CONTROL_ACTION, token: id }, null, 2)}\n`;
  writeFileSync(temporary, body, { mode: 0o600, flag: "wx" });
  renameSync(temporary, path);
  return path;
}

/** Parse one response file; a protocol violation is fatal, absence is not. */
function readControlResponse(path, id) {
  const info = lstatOrNull(path);
  if (info === null) return null;
  if (info.isSymbolicLink()) throw fail("recovery", "the fixture control response must not be a symbolic link");
  if (!info.isFile()) throw fail("recovery", "the fixture control response is not a regular file");
  if (info.size > CONTROL_MAX_BYTES) throw fail("recovery", "the fixture control response is too large");
  let parsed;
  try {
    parsed = JSON.parse(readFileSync(path, "utf8"));
  } catch {
    throw fail("recovery", "the fixture control response is not valid JSON");
  }
  if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw fail("recovery", "the fixture control response is not an object");
  }
  if (parsed.token !== id) throw fail("recovery", "the fixture control response identifier does not match this request");
  if (parsed.ready !== true) throw fail("recovery", "the fixture reported that its private gateway did not become ready");
  return {
    ready: true,
    restarts: Number.isInteger(parsed.restarts) && parsed.restarts >= 0 ? parsed.restarts : undefined,
  };
}

/** Wait, bounded, for the fixture to acknowledge this exact identifier. */
export async function awaitControlResponse(fixture, id, { timeoutMs = 90_000, intervalMs = 250, signal } = {}) {
  assertControlId(id);
  const path = controlPath(fixture, RESTART_RESPONSE_FILE);
  let answer;
  await waitFor(
    () => {
      answer = readControlResponse(path, id);
      return answer !== null;
    },
    { timeoutMs, intervalMs, signal, label: "the private gateway to report itself ready again" },
  );
  return answer;
}

/**
 * Ask the fixture to replace only its own gateway, then wait for the ack. Both
 * handshake files are removed afterwards on every path: success, failure and
 * cancellation.
 */
export async function requestGatewayRestart(fixture, { id = controlId(), timeoutMs = 90_000, intervalMs = 250, signal } = {}) {
  assertControlId(id);
  if (fixture === null || typeof fixture !== "object" || fixture.restartSupported !== true) {
    throw fail("recovery", "this fixture does not declare restartSupported");
  }
  removeControlFiles(fixture);
  writeControlRequest(fixture, id);
  try {
    return await awaitControlResponse(fixture, id, { timeoutMs, intervalMs, signal });
  } finally {
    removeControlFiles(fixture);
  }
}

/** Minimal HTTP/1.1 GET over a Unix socket with a bounded JSON body. */
export function unixJson(socketPath, path, { timeoutMs = 10_000, signal } = {}) {
  return new Promise((resolvePromise, reject) => {
    if (signal?.aborted) {
      reject(abortError(signal));
      return;
    }
    let settled = false;
    let timer;
    const finish = (error, value) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      signal?.removeEventListener("abort", onAbort);
      if (error) reject(error);
      else resolvePromise(value);
    };
    const onAbort = () => finish(abortError(signal));
    signal?.addEventListener("abort", onAbort, { once: true });
    timer = setTimeout(() => {
      request.destroy();
      finish(fail("status", "status request timed out"));
    }, timeoutMs);
    const request = httpRequest({ socketPath, path, method: "GET", headers: { accept: "application/json" } }, response => {
      let body = "";
      response.setEncoding("utf8");
      response.on("data", chunk => {
        if (body.length <= STATUS_MAX_BYTES) body += chunk;
      });
      response.on("end", () => {
        if (response.statusCode !== 200) {
          finish(fail("status", `status endpoint answered ${Number(response.statusCode) || 0}`));
          return;
        }
        if (body.length > STATUS_MAX_BYTES) {
          finish(fail("status", "status response is too large"));
          return;
        }
        let parsed;
        try {
          parsed = JSON.parse(body);
        } catch {
          finish(fail("status", "status response is not JSON"));
          return;
        }
        finish(null, parsed);
      });
      response.on("error", () => finish(fail("status", "status response failed")));
    });
    request.on("error", () => finish(fail("status", "status request failed")));
    request.end();
  });
}

/**
 * Read-only proof, over the fixture socket only, that this daemon owns the
 * fixture state directory and that its runtime is ready. Runs before any
 * docker command so a mismatched or ordinary daemon cannot be mutated.
 */
export async function assertDockairStatus(fixture, { timeoutMs = 10_000, signal } = {}) {
  if (fixture === null || typeof fixture !== "object" || typeof fixture.socket !== "string") {
    throw fail("status", "a validated fixture is required before reading status");
  }
  const status = await unixJson(fixture.socket, "/dockair/status", { timeoutMs, signal });
  if (status === null || typeof status !== "object" || Array.isArray(status)) {
    throw fail("status", "status response is not an object");
  }
  if (status.dataDir !== fixture.dataDir) throw fail("status", "status dataDir is not the fixture state directory");
  if (status.runtime !== "ready") throw fail("status", "status runtime is not ready");
  return {
    runtime: "ready",
    dataDir: fixture.dataDir,
    version: typeof status.version === "string" ? status.version.slice(0, 32) : undefined,
  };
}

/**
 * Minimal JSON request with a bounded body: a GET by default, or a POST of a
 * JSON object when `body` is given. Any 2xx status is accepted. The timeout is
 * a plain timer that is always cleared, so a finished or aborted request never
 * leaves a live timer (and therefore a lingering process) behind.
 */
export async function httpJson(url, { timeoutMs = 10_000, signal, body } = {}) {
  if (!Number.isInteger(timeoutMs) || timeoutMs <= 0) throw new TypeError("timeout must be a positive integer");
  if (body !== undefined && (body === null || typeof body !== "object" || Array.isArray(body))) {
    throw new TypeError("request body must be a JSON object");
  }
  if (signal?.aborted) throw abortError(signal);
  const controller = new AbortController();
  const onAbort = () => controller.abort();
  signal?.addEventListener("abort", onAbort, { once: true });
  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    controller.abort();
  }, timeoutMs);
  try {
    const request =
      body === undefined
        ? { headers: { accept: "application/json" } }
        : { method: "POST", headers: { accept: "application/json", "content-type": "application/json" }, body: JSON.stringify(body) };
    let response;
    try {
      response = await fetch(url, { ...request, signal: controller.signal });
    } catch {
      if (signal?.aborted) throw abortError(signal);
      if (timedOut) throw fail("request", "guest endpoint request timed out");
      throw fail("request", "guest endpoint request failed");
    }
    let text;
    try {
      text = await response.text();
    } catch {
      if (signal?.aborted) throw abortError(signal);
      if (timedOut) throw fail("request", "guest endpoint request timed out");
      throw fail("request", "guest endpoint response failed");
    }
    if (!response.ok) throw fail("request", `guest endpoint answered ${Number(response.status) || 0}`);
    if (text.length > STATUS_MAX_BYTES) throw fail("request", "guest endpoint response is too large");
    try {
      return JSON.parse(text);
    } catch {
      throw fail("request", "guest endpoint returned invalid JSON");
    }
  } finally {
    clearTimeout(timer);
    signal?.removeEventListener("abort", onAbort);
  }
}

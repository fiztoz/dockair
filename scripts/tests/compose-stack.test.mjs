import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { chmod, mkdir, mkdtemp, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { createServer as createHttpServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { node, test } from "./test-harness.mjs";
import {
  WORKDIR_PREFIX,
  assertRemovablePath,
  createWorkdir,
  httpJson,
  removeWorkdir,
  uniqueProject,
  validateVerifyRoot,
} from "../../examples/compose-watch/verify-lib.mjs";

// Offline proof of the build-free web app + PostgreSQL + Redis example: its
// standard-library clients against scripted fake peers, the verifier's owned
// names and fixture gate, and the Compose file's cached-image contract. No
// Docker daemon, VM, image or package is reachable from these tests.

const example = fileURLToPath(new URL("../../examples/compose-stack/", import.meta.url));
const verifier = join(example, "verify.mjs");
const clients = fileURLToPath(new URL("./fixtures/compose-stack-clients.py", import.meta.url));
const STACK_WORKDIR = "dockair-compose-stack-";

function run(command, args, { env = process.env, timeoutMs = 30_000 } = {}) {
  const child = spawn(command, args, { env, stdio: ["ignore", "pipe", "pipe"] });
  let stdout = "";
  let stderr = "";
  child.stdout.setEncoding("utf8");
  child.stderr.setEncoding("utf8");
  child.stdout.on("data", chunk => (stdout += chunk));
  child.stderr.on("data", chunk => (stderr += chunk));
  const timer = setTimeout(() => child.kill("SIGKILL"), timeoutMs);
  return new Promise(resolvePromise =>
    child.once("close", code => {
      clearTimeout(timer);
      resolvePromise({ code, stdout, stderr });
    }),
  );
}

/** A private fixture root like the native one, with a status-only socket. */
async function stackFixture(descriptor) {
  const root = await mkdtemp(join(tmpdir(), "dockair-stack-root-"));
  await chmod(root, 0o700);
  const tmp = join(root, "tmp");
  const dockerConfig = join(root, "docker-config");
  const socketPath = join(root, "docker.sock");
  const state = join(root, "state");
  await mkdir(tmp, { mode: 0o700 });
  await mkdir(dockerConfig, { mode: 0o700 });
  await writeFile(join(root, "fixture.json"), `${JSON.stringify({ dataDir: state, ...descriptor })}\n`);
  const server = createHttpServer((request, response) => {
    response.writeHead(200, { "content-type": "application/json" });
    response.end(JSON.stringify({ version: "test", runtime: "ready", dataDir: state }));
  });
  await new Promise((resolvePromise, reject) => {
    server.once("error", reject);
    server.listen(socketPath, resolvePromise);
  });
  return {
    root,
    env: { ...process.env, DOCKAIR_VERIFY_ROOT: root, DOCKER_HOST: `unix://${socketPath}`, DOCKER_CONFIG: dockerConfig, TMPDIR: tmp },
    close: async () => {
      await new Promise(resolvePromise => server.close(resolvePromise));
      await rm(root, { recursive: true, force: true });
    },
  };
}

test(
  "the standard-library clients speak SCRAM, the extended query protocol and RESP",
  async () => {
    // -B keeps bytecode out of the example's bind-mounted bootstrap directory.
    const result = await run("python3", ["-I", "-B", clients, join(example, "bootstrap")]);
    assert.equal(result.code, 0, `${result.stdout}${result.stderr}`);
    assert.match(result.stdout, /compose-stack-clients-ok/u);
    assert.equal(existsSync(join(example, "bootstrap", "__pycache__")), false);
  },
  60_000,
);

test("the stack verifier mints its own owned project and workdir names", async t => {
  const project = uniqueProject("dockair-stack");
  assert.match(project, /^dockair-stack-[0-9a-f]{10}$/u);
  assert.match(uniqueProject(), /^dockair-watch-[0-9a-f]{10}$/u, "the Watch default is unchanged");
  for (const prefix of ["stack", "dockair-", "dockair-Stack", "dockair-stack/..", ""]) {
    assert.throws(() => uniqueProject(prefix), /not an owned dockair-\* prefix/u, JSON.stringify(prefix));
  }

  const base = await mkdtemp(join(tmpdir(), "dockair-stack-base-"));
  t.after(() => rm(base, { recursive: true, force: true }));
  const stack = createWorkdir(base, STACK_WORKDIR);
  assert.ok(stack.startsWith(join(base, STACK_WORKDIR)));
  const watch = createWorkdir(base);
  assert.ok(watch.startsWith(join(base, WORKDIR_PREFIX)));
  assert.throws(() => assertRemovablePath(watch, base, STACK_WORKDIR), /not an owned dockair-compose-stack-\* workdir/u);
  assert.throws(() => assertRemovablePath(stack, base), /not an owned dockair-compose-watch-\* workdir/u);
  for (const prefix of ["dockair-compose-stack", "../dockair-x-", "dockair-*-", "other-"]) {
    assert.throws(() => createWorkdir(base, prefix), /not an owned dockair-\*- prefix/u, prefix);
  }
  removeWorkdir(stack, base, STACK_WORKDIR);
  removeWorkdir(watch, base);
  assert.deepEqual(await readdir(base), []);
});

test("the fixture gate accepts only the requested fixture kind", async t => {
  const fixture = await stackFixture({ kind: "compose-stack", restartSupported: true });
  t.after(() => fixture.close());
  const described = validateVerifyRoot(fixture.env, "compose-stack");
  assert.equal(described.kind, "compose-stack");
  assert.equal(described.restartSupported, true);
  assert.throws(() => validateVerifyRoot(fixture.env), /not a compose-watch fixture/u, "the Watch verifier must refuse it");
});

test("httpJson posts a JSON object and accepts any 2xx answer", async t => {
  const server = createHttpServer((request, response) => {
    let text = "";
    request.setEncoding("utf8");
    request.on("data", chunk => (text += chunk));
    request.on("end", () => {
      response.writeHead(request.method === "POST" ? 201 : 200, { "content-type": "application/json" });
      response.end(JSON.stringify({ method: request.method, type: request.headers["content-type"] ?? null, body: text }));
    });
  });
  await new Promise(resolvePromise => server.listen(0, "127.0.0.1", resolvePromise));
  t.after(async () => {
    server.closeAllConnections();
    await new Promise(resolvePromise => server.close(resolvePromise));
  });
  const url = `http://127.0.0.1:${server.address().port}/notes`;
  assert.deepEqual(await httpJson(url, { timeoutMs: 5_000 }), { method: "GET", type: null, body: "" });
  assert.deepEqual(await httpJson(url, { timeoutMs: 5_000, body: { body: "note", tag: "infra" } }), {
    method: "POST",
    type: "application/json",
    body: '{"body":"note","tag":"infra"}',
  });
  for (const body of [null, "text", ["array"]]) {
    await assert.rejects(httpJson(url, { timeoutMs: 5_000, body }), /request body must be a JSON object/u);
  }
});

test("the verifier refuses arguments and a fixture without restart support before any docker command", async t => {
  const bin = await mkdtemp(join(tmpdir(), "dockair-stack-bin-"));
  t.after(() => rm(bin, { recursive: true, force: true }));
  const marker = join(bin, "docker-was-called");
  await writeFile(join(bin, "docker"), `#!/bin/sh\ntouch '${marker}'\nexit 1\n`);
  await chmod(join(bin, "docker"), 0o755);

  const positional = await run(node, [verifier, "dockair-chosen"], { env: { ...process.env, PATH: `${bin}:${process.env.PATH}` } });
  assert.equal(positional.code, 2);
  assert.match(positional.stderr, /refusing positional arguments/u);

  const fixture = await stackFixture({ kind: "compose-stack" });
  t.after(() => fixture.close());
  const refused = await run(node, [verifier], { env: { ...fixture.env, PATH: `${bin}:${process.env.PATH}` } });
  assert.equal(refused.code, 1);
  assert.match(refused.stderr, /fixture failed: the stack verifier needs a fixture that declares restartSupported/u);
  assert.equal(existsSync(marker), false, "no docker command may run before the fixture gate passes");
  assert.deepEqual(await readdir(join(fixture.root, "tmp")), [], "no workdir may be created");
});

test("the example compose file keeps the cached-image stack contract", async () => {
  const compose = await readFile(join(example, "compose.yaml"), "utf8");
  assert.doesNotMatch(compose, /^\s*build:/mu, "the example must not build");
  assert.doesNotMatch(compose, /network_mode:/u, "services must share the project network for service DNS");
  assert.equal((compose.match(/^ {4}pull_policy: never$/gmu) ?? []).length, 3, "every service must refuse pulls");
  const images = [...compose.matchAll(/^ {4}image: (\S+)$/gmu)].map(match => match[1]);
  assert.deepEqual(images, ["python:3.12-alpine", "postgres:17.6-alpine", "redis:7.4.5-alpine"]);
  assert.equal((compose.match(/^ {4}cpus: 1$/gmu) ?? []).length, 3, "every service must set its CPUs");
  assert.equal((compose.match(/^ {4}mem_limit: \d+m$/gmu) ?? []).length, 3, "every service must set its memory");
  assert.equal((compose.match(/^ {4}healthcheck:$/gmu) ?? []).length, 3, "every service must report health");
  assert.equal((compose.match(/condition: service_healthy$/gmu) ?? []).length, 2, "the app must wait for both stores");
  assert.match(compose, /^ {4}user: "1000:1000"$/mu, "the app must run as an unprivileged user");

  // Only the app is published, on host loopback with an automatic port.
  assert.deepEqual([...compose.matchAll(/^ {6}- "([^"]*::?\d+)"$/gmu)].map(match => match[1]), ["127.0.0.1::8080"]);
  assert.equal((compose.match(/^ {4}ports:$/gmu) ?? []).length, 1);

  // Code and migrations arrive only through Watch; the runtime is read-only.
  const watched = [...compose.matchAll(/^\s+- action: (\S+)\n\s+path: (\S+)\n\s+target: (\S+)$/gmu)].map(match => match.slice(1));
  // Compose 5.7.0's initial sync never restarts a service, so migrations must
  // not depend on `sync+restart`; the dev server applies them when synced.
  assert.deepEqual(watched, [
    ["sync", "./src", "/tmp/app/src"],
    ["sync", "./migrations", "/tmp/app/migrations"],
  ]);
  assert.match(compose, /^ {6}- \.\/bootstrap:\/bootstrap:ro$/mu);
  assert.equal((compose.match(/initial_sync: true/gu) ?? []).length, 2);

  // Both stores persist on journaled ext4 volumes.
  assert.match(compose, /^ {6}- database:\/var\/lib\/postgresql\/data$/mu);
  assert.match(compose, /^ {6}- cache:\/data$/mu);
  assert.equal((compose.match(/^ {6}type: ext4$/gmu) ?? []).length, 2);
  assert.match(compose, /--appendonly, "yes"/u, "Redis must persist through its append-only file");

  for (const path of ["src/routes.py", "migrations/0001_create_notes.sql", "changes/0002_add_note_tag.sql", "changes/routes.py"]) {
    assert.ok(existsSync(join(example, path)), `${path} must exist`);
  }
});

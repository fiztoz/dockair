import assert from "node:assert/strict";
import { execFile, spawn } from "node:child_process";
import { chmod, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createServer } from "node:net";
import { promisify } from "node:util";
import { node, test, type TestContext } from "./test-harness.ts";

const execute = promisify(execFile);
const wrapper = new URL("../docker-reconnect.mjs", import.meta.url).pathname;
const host = "unix:///private/tmp/dockair-reconnect-test.sock";
type Fixture = Awaited<ReturnType<typeof fixture>>;
interface ChildResult {
  code?: number | null;
  signal?: NodeJS.Signals | null;
  stdout: Buffer;
  stderr: Buffer;
  watchdog?: boolean;
}

async function fixture(t: TestContext, mode: string) {
  const directory = await mkdtemp(join(tmpdir(), "dockair-reconnect-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const binary = join(directory, "docker");
  const log = join(directory, "calls.jsonl");
  await writeFile(binary, `#!${node}
const fs = require('node:fs');
const args = process.argv.slice(2);
if (process.env.TEST_MODE === 'hang') process.on('SIGTERM', () => {});
fs.writeFileSync(process.env.TEST_CALLS + '.pid', String(process.pid));
fs.appendFileSync(process.env.TEST_CALLS, JSON.stringify(args) + '\\n');
const attempts = fs.readFileSync(process.env.TEST_CALLS, 'utf8').trim().split('\\n').length;
const mode = process.env.TEST_MODE;
if (mode === 'missing') { console.error('Error: No such container: proof'); process.exit(1); }
if (mode === 'permission') { console.error('permission denied at ' + process.env.DOCKER_HOST); process.exit(1); }
if (mode === 'api') { console.error('Error response from daemon: API 500 at ' + process.env.DOCKER_HOST); process.exit(1); }
if (mode === 'hang') { console.log('[]'); setInterval(() => {}, 1000); }
else if (mode === 'echo' || mode === 'slow-echo') {
  process.stdin.pipe(process.stdout);
  process.stderr.write(Buffer.from([0, 255, 128, 10]));
  process.exitCode = 7;
  if (mode === 'slow-echo') setTimeout(() => {}, 600);
}
else if (mode === 'outage' || attempts < 3) {
  console.log('[]');
  console.error('failed to connect to the docker API at ' + process.env.DOCKER_HOST + '; dial unix /private/tmp/dockair-reconnect-test.sock: connect: ' + (attempts % 2 ? 'no such file or directory' : 'connection refused'));
  process.exit(1);
} else { console.log(JSON.stringify([{ Id: 'proof', State: { Running: true } }])); }
`);
  await chmod(binary, 0o700);
  const env: NodeJS.ProcessEnv & { TEST_CALLS: string; TEST_MODE: string; DOCKAIR_DOCKER_BIN: string; DOCKER_HOST: string } =
    { ...process.env, DOCKAIR_DOCKER_BIN: binary, DOCKER_HOST: host, TEST_CALLS: log, TEST_MODE: mode };
  delete env.DOCKER_CONTEXT;
  delete env.DOCKAIR_DOCKER_TIMEOUT_MS;
  return { env, calls: async () => (await readFile(log, "utf8")).trim().split("\n").map(JSON.parse) };
}

async function watchedChild(t: TestContext, f: Fixture, args: string[], timeout: number) {
  const child = spawn(node, [wrapper, ...args], { env: f.env });
  const output: [Buffer[], Buffer[]] = [[], []];
  child.stdout.on("data", data => output[0].push(data));
  child.stderr.on("data", data => output[1].push(data));
  const cleanup = async () => {
    const pid = Number(await readFile(f.env.TEST_CALLS + ".pid", "utf8").catch(() => "0"));
    if (pid) { try { process.kill(pid, "SIGKILL"); } catch (error) { if (error.code !== "ESRCH") throw error; } }
    child.kill("SIGKILL");
  };
  t.after(cleanup);
  let timer: ReturnType<typeof setTimeout> | undefined;
  const closed = new Promise<ChildResult>((resolve, reject) => {
    child.once("error", reject);
    child.once("close", (code, signal) => {
      clearTimeout(timer);
      resolve({ code, signal, stdout: Buffer.concat(output[0]), stderr: Buffer.concat(output[1]) });
    });
  });
  const finished = Promise.race([closed, new Promise<ChildResult>((resolve, reject) => {
    timer = setTimeout(() => {
      cleanup().then(() => resolve({ watchdog: true, stdout: Buffer.alloc(0), stderr: Buffer.alloc(0) }), reject);
    }, timeout);
  })]);
  return { child, closed, finished };
}

async function waitForCall(f: Fixture) {
  for (let attempt = 0; attempt < 200; attempt++) {
    if ((await f.calls().catch(() => [])).length) return;
    await new Promise(resolve => setTimeout(resolve, 10));
  }
  assert.fail("fake Docker did not start");
}

test("hung inspection is bounded by the inspection budget", async t => {
  const f = await fixture(t, "hang");
  f.env.DOCKAIR_DOCKER_TIMEOUT_MS = "600";
  const run = await watchedChild(t, f, ["inspect", "proof"], 2000);
  const result = await run.finished;
  assert.equal(result.watchdog, undefined, "inspection exceeded the shortened budget");
  assert.equal(result.code, 1);
  assert.equal(result.stdout.length, 0, "incomplete inspection output must not escape");
  assert.match(result.stderr.toString(), /inspection.*timed out/i);
  assert.equal((await f.calls()).length, 1);
  const pid = Number(await readFile(f.env.TEST_CALLS + ".pid", "utf8"));
  assert.throws(() => process.kill(pid, 0), error => error.code === "ESRCH");
});

test("cancellation reaps signal-resistant inspection and ordinary children", async t => {
  for (const args of [["inspect", "proof"], ["exec", "proof", "sh"], ["rm", "proof"]]) {
    const f = await fixture(t, "hang");
    if (args[0] !== "inspect") f.env.DOCKER_HOST = "tcp://127.0.0.1:2375";
    const run = await watchedChild(t, f, args, 2000);
    await waitForCall(f);
    run.child.kill("SIGTERM");
    const result = await run.finished;
    assert.equal(result.watchdog, undefined, "signal-resistant child blocked cancellation");
    assert.equal(result.code, null);
    assert.equal(result.signal, "SIGTERM");
    const pid = Number(await readFile(f.env.TEST_CALLS + ".pid", "utf8"));
    assert.throws(() => process.kill(pid, 0), error => error.code === "ESRCH");
    assert.equal((await f.calls()).length, 1);
  }
});

test("repeated transport failures share one inspection budget", async t => {
  const f = await fixture(t, "outage");
  f.env.DOCKAIR_DOCKER_TIMEOUT_MS = "900";
  const run = await watchedChild(t, f, ["container", "inspect", "proof"], 2000);
  const result = await run.finished;
  assert.equal(result.watchdog, undefined);
  assert.equal(result.code, 1);
  assert.ok((await f.calls()).length >= 2);
});

test("invalid or oversized budget overrides keep normal recovery", async t => {
  for (const value of ["0", "-1", "1.5", "30001", "invalid"]) {
    const f = await fixture(t, "recover");
    f.env.DOCKAIR_DOCKER_TIMEOUT_MS = value;
    const result = await execute(node, [wrapper, "inspect", "proof"], { env: f.env, timeout: 5000 });
    assert.deepEqual(JSON.parse(result.stdout), [{ Id: "proof", State: { Running: true } }]);
    assert.equal((await f.calls()).length, 3);
  }
});

test("a spawn failure exits promptly without a lingering deadline timer", async t => {
  const f = await fixture(t, "hang");
  f.env.DOCKAIR_DOCKER_BIN += "-absent";
  const run = await watchedChild(t, f, ["inspect", "proof"], 2000);
  const result = await run.finished;
  assert.equal(result.watchdog, undefined);
  assert.equal(result.code, 127);
  assert.match(result.stderr.toString(), /ENOENT/);
});

test("inspection survives missing/refused socket without leaking failed JSON", async t => {
  const f = await fixture(t, "recover");
  const args = ["inspect", "--type", "container", "proof"];
  const result = await execute(node, [wrapper, ...args], { env: f.env, timeout: 5000 });
  assert.deepEqual(JSON.parse(result.stdout), [{ Id: "proof", State: { Running: true } }]);
  assert.equal(result.stderr, "");
  assert.deepEqual(await f.calls(), [args, args, args]);
});

test("Docker global options before inspect retain local-socket retry behavior", async t => {
  for (const options of [["--log-level", "debug"], ["-l", "debug"], ["--log-level=debug"], ["--config", "/unused/config"], ["--debug"]]) {
    const f = await fixture(t, "recover");
    const args = [...options, "inspect", "--type", "container", "proof"];
    const result = await execute(node, [wrapper, ...args], { env: f.env, timeout: 5000 });
    assert.deepEqual(JSON.parse(result.stdout), [{ Id: "proof", State: { Running: true } }]);
    assert.equal(result.stderr, "");
    assert.deepEqual(await f.calls(), [args, args, args]);
  }
});

test("missing containers, permissions, context/host overrides and mutations are never retried", async t => {
  const cases: Array<[string, string[], NodeJS.ProcessEnv]> = [
    ["missing", ["inspect", "proof"], {}],
    ["permission", ["container", "inspect", "proof"], {}],
    ["api", ["inspect", "proof"], {}],
    ["outage", ["rm", "--force", "proof"], {}],
    ["outage", ["inspect", "proof"], { DOCKER_HOST: "tcp://127.0.0.1:2375" }],
    ["outage", ["inspect", "proof"], { DOCKER_CONTEXT: "other" }],
    ["outage", ["inspect", "--host", "unix:///other.sock", "proof"], {}],
    ["outage", ["--host", "unix:///other.sock", "inspect", "proof"], {}],
    ["outage", ["--context=other", "inspect", "proof"], {}],
    ["outage", ["-Hunix:///other.sock", "inspect", "proof"], {}],
    ["outage", ["-cother", "inspect", "proof"], {}],
  ];
  for (const [mode, args, extra] of cases) {
    const f = await fixture(t, mode);
    await assert.rejects(execute(node, [wrapper, ...args], {
      env: { ...f.env, ...extra }, timeout: 3000,
    }), error => error.code === 1);
    assert.deepEqual(await f.calls(), [args]);
  }
});

test("ordinary exec preserves binary stdin/stdout and nonzero exit", async t => {
  const f = await fixture(t, "echo");
  f.env.DOCKER_HOST = "tcp://127.0.0.1:2375";
  const args = ["exec", "-i", "proof", "sh", "-c", "cat"];
  const payload = Buffer.from(Array.from({ length: 4096 }, (_, index) => index % 256));
  const child = spawn(node, [wrapper, ...args], { env: f.env });
  const output: Buffer[] = [];
  const errors: Buffer[] = [];
  child.stdout.on("data", data => output.push(data));
  child.stderr.on("data", data => errors.push(data));
  child.stdin.end(payload);
  const code = await new Promise<number | null>((resolve, reject) => { child.once("error", reject); child.once("close", resolve); });
  assert.equal(code, 7);
  assert.deepEqual(Buffer.concat(output), payload);
  assert.deepEqual(Buffer.concat(errors), Buffer.from([0, 255, 128, 10]));
  assert.deepEqual(await f.calls(), [args]);
});

test("local exec outlives preflight budget and preserves binary streams exactly once", async t => {
  const f = await fixture(t, "slow-echo");
  f.env.DOCKAIR_DOCKER_TIMEOUT_MS = "100";
  const path = f.env.TEST_CALLS.replace("calls.jsonl", "docker.sock");
  f.env.DOCKER_HOST = "unix://" + path;
  const server = createServer(socket => socket.end());
  await new Promise((resolve, reject) => { server.once("error", reject); server.listen(path, resolve); });
  t.after(() => new Promise(resolve => server.close(resolve)));
  const args = ["container", "exec", "-i", "proof", "sh", "-c", "cat"];
  const run = await watchedChild(t, f, args, 2000);
  const payload = Buffer.from(Array.from({ length: 4096 }, (_, index) => index % 256));
  run.child.stdin.end(payload);
  const result = await run.finished;
  assert.equal(result.watchdog, undefined);
  assert.equal(result.code, 7);
  assert.deepEqual(result.stdout, payload);
  assert.deepEqual(result.stderr, Buffer.from([0, 255, 128, 10]));
  assert.deepEqual(await f.calls(), [args]);
});

test("expired exec preflight still delegates once without replay", async t => {
  const f = await fixture(t, "echo");
  f.env.DOCKAIR_DOCKER_TIMEOUT_MS = "100";
  f.env.DOCKER_HOST = "unix://" + f.env.TEST_CALLS.replace("calls.jsonl", "absent.sock");
  const args = ["exec", "proof", "sh", "-c", "cat"];
  const run = await watchedChild(t, f, args, 2000);
  run.child.stdin.end("one command\n");
  const result = await run.finished;
  assert.equal(result.watchdog, undefined);
  assert.equal(result.code, 7);
  assert.equal(result.stdout.toString(), "one command\n");
  assert.deepEqual(await f.calls(), [args]);
});

test("exec waits for an absent Unix socket, then launches a failing command only once", async t => {
  const f = await fixture(t, "echo");
  const path = f.env.TEST_CALLS.replace("calls.jsonl", "docker.sock");
  f.env.DOCKER_HOST = "unix://" + path;
  const args = ["exec", "-i", "-u", "root", "proof", "sh", "-c", "cat"];
  const child = spawn(node, [wrapper, ...args], { env: f.env });
  const output: Buffer[] = [];
  child.stdout.on("data", data => output.push(data));
  const closed = new Promise<number | null>((resolve, reject) => { child.once("error", reject); child.once("close", resolve); });
  t.after(() => child.kill("SIGKILL"));
  child.stdin.end("one command\n");
  await new Promise(resolve => setTimeout(resolve, 300));
  assert.deepEqual(await f.calls().catch(() => []), [], "the command cannot launch while the socket is absent");
  const server = createServer(socket => socket.end());
  await new Promise((resolve, reject) => { server.once("error", reject); server.listen(path, resolve); });
  t.after(() => new Promise(resolve => server.close(resolve)));
  assert.equal(await closed, 7);
  assert.equal(Buffer.concat(output).toString(), "one command\n");
  assert.deepEqual(await f.calls(), [args]);
});

test("cancelling inspection stops retries and preserves the termination signal", async t => {
  const f = await fixture(t, "outage");
  const child = spawn(node, [wrapper, "inspect", "proof"], { env: f.env });
  const closed = new Promise((resolve, reject) => {
    child.once("error", reject);
    child.once("close", (code, signal) => resolve({ code, signal }));
  });
  t.after(() => child.kill("SIGKILL"));
  for (let attempt = 0; attempt < 100; attempt++) {
    if ((await f.calls().catch(() => [])).length) break;
    await new Promise(resolve => setTimeout(resolve, 10));
  }
  child.kill("SIGTERM");
  assert.deepEqual(await closed, { code: null, signal: "SIGTERM" });
  assert.equal((await f.calls()).length, 1);
});

test("cancelling an exec preflight never starts the command", async t => {
  const f = await fixture(t, "echo");
  f.env.DOCKER_HOST = "unix://" + f.env.TEST_CALLS.replace("calls.jsonl", "absent.sock");
  const child = spawn(node, [wrapper, "exec", "proof", "sh", "-c", "echo mutation"], { env: f.env });
  const closed = new Promise((resolve, reject) => {
    child.once("error", reject);
    child.once("close", (code, signal) => resolve({ code, signal }));
  });
  t.after(() => child.kill("SIGKILL"));
  await new Promise(resolve => setTimeout(resolve, 200));
  child.kill("SIGTERM");
  assert.deepEqual(await closed, { code: null, signal: "SIGTERM" });
  assert.deepEqual(await f.calls().catch(() => []), []);
});

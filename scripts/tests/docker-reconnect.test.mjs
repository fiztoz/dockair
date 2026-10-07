import assert from "node:assert/strict";
import { execFile, spawn } from "node:child_process";
import { chmod, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createServer } from "node:net";
import { promisify } from "node:util";
import { test } from "node:test";

const execute = promisify(execFile);
const wrapper = new URL("../docker-reconnect.mjs", import.meta.url).pathname;
const host = "unix:///private/tmp/dockair-reconnect-test.sock";

async function fixture(t, mode) {
  const directory = await mkdtemp(join(tmpdir(), "dockair-reconnect-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const binary = join(directory, "docker");
  const log = join(directory, "calls.jsonl");
  await writeFile(binary, `#!${process.execPath}
const fs = require('node:fs');
const args = process.argv.slice(2);
fs.appendFileSync(process.env.TEST_CALLS, JSON.stringify(args) + '\\n');
const attempts = fs.readFileSync(process.env.TEST_CALLS, 'utf8').trim().split('\\n').length;
const mode = process.env.TEST_MODE;
if (mode === 'missing') { console.error('Error: No such container: proof'); process.exit(1); }
if (mode === 'permission') { console.error('permission denied at ' + process.env.DOCKER_HOST); process.exit(1); }
if (mode === 'echo') { process.stdin.pipe(process.stdout); process.exitCode = 7; }
else if (mode === 'outage' || attempts < 3) {
  console.log('[]');
  console.error('failed to connect to the docker API at ' + process.env.DOCKER_HOST + '; dial unix /private/tmp/dockair-reconnect-test.sock: connect: ' + (attempts % 2 ? 'no such file or directory' : 'connection refused'));
  process.exit(1);
} else { console.log(JSON.stringify([{ Id: 'proof', State: { Running: true } }])); }
`);
  await chmod(binary, 0o700);
  const env = { ...process.env, DOCKAIR_DOCKER_BIN: binary, DOCKER_HOST: host, TEST_CALLS: log, TEST_MODE: mode };
  delete env.DOCKER_CONTEXT;
  return { env, calls: async () => (await readFile(log, "utf8")).trim().split("\n").map(JSON.parse) };
}

test("inspection survives missing/refused socket without leaking failed JSON", async t => {
  const f = await fixture(t, "recover");
  const args = ["inspect", "--type", "container", "proof"];
  const result = await execute(process.execPath, [wrapper, ...args], { env: f.env, timeout: 5000 });
  assert.deepEqual(JSON.parse(result.stdout), [{ Id: "proof", State: { Running: true } }]);
  assert.equal(result.stderr, "");
  assert.deepEqual(await f.calls(), [args, args, args]);
});

test("missing containers, permissions, context/host overrides and mutations are never retried", async t => {
  const cases = [
    ["missing", ["inspect", "proof"], {}],
    ["permission", ["container", "inspect", "proof"], {}],
    ["outage", ["rm", "--force", "proof"], {}],
    ["outage", ["inspect", "proof"], { DOCKER_HOST: "tcp://127.0.0.1:2375" }],
    ["outage", ["inspect", "proof"], { DOCKER_CONTEXT: "other" }],
    ["outage", ["inspect", "--host", "unix:///other.sock", "proof"], {}],
  ];
  for (const [mode, args, extra] of cases) {
    const f = await fixture(t, mode);
    await assert.rejects(execute(process.execPath, [wrapper, ...args], {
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
  const child = spawn(process.execPath, [wrapper, ...args], { env: f.env });
  const output = [];
  child.stdout.on("data", data => output.push(data));
  child.stdin.end(payload);
  const code = await new Promise((resolve, reject) => { child.once("error", reject); child.once("close", resolve); });
  assert.equal(code, 7);
  assert.deepEqual(Buffer.concat(output), payload);
  assert.deepEqual(await f.calls(), [args]);
});

test("exec waits for an absent Unix socket, then launches a failing command only once", async t => {
  const f = await fixture(t, "echo");
  const path = f.env.TEST_CALLS.replace("calls.jsonl", "docker.sock");
  f.env.DOCKER_HOST = "unix://" + path;
  const args = ["exec", "-i", "-u", "root", "proof", "sh", "-c", "cat"];
  const child = spawn(process.execPath, [wrapper, ...args], { env: f.env });
  const output = [];
  child.stdout.on("data", data => output.push(data));
  const closed = new Promise((resolve, reject) => { child.once("error", reject); child.once("close", resolve); });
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
  const child = spawn(process.execPath, [wrapper, "inspect", "proof"], { env: f.env });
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
  const child = spawn(process.execPath, [wrapper, "exec", "proof", "sh", "-c", "echo mutation"], { env: f.env });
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

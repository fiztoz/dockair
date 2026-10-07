// A native-backed duplex check: fixture-only tests do not cover the runtime relay.
import assert from "node:assert/strict";
import { spawn, execFile } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { promisify } from "node:util";

const execute = promisify(execFile);
const native = process.argv.includes("--native");
const stress = process.argv.includes("--stress");
assert.ok(process.argv.slice(2).every(argument => ["--native", "--stress"].includes(argument)),
  "usage: node verify-exec-stream.mjs [--native] [--stress]");
const docker = process.env.DOCKAIR_VERIFY_DOCKER ?? "docker";
const image = process.env.DOCKAIR_VERIFY_IMAGE ?? "alpine:3.22";
const owner = randomBytes(12).toString("hex");
const name = "dockair-exec-stream-" + owner;
const label = "dockair.verify.exec-stream";
const options = { timeout: 30_000, maxBuffer: 1024 * 1024 };
const cli = async args => (await execute(docker, args, options)).stdout.trim();
assert.equal(await cli(["info", "--format", "{{.OperatingSystem}}"]), "DockAir on macOS",
  "Select a DockAir endpoint with DOCKER_HOST or DOCKAIR_VERIFY_DOCKER");

let container;
const children = new Set();
const command = native ? "container" : docker;
const target = () => native ? name : container;
async function transfer(round, size, { pause = 0, script = "cat", channel = "stdout", exit = 0 } = {}) {
  const payload = Buffer.alloc(size);
  for (let index = 0; index < payload.length; index++) payload[index] = index % 251;
  const expected = createHash("sha256").update(payload).digest("hex");
  const started = performance.now();
  const result = await new Promise((resolve, reject) => {
    const child = spawn(command, ["exec", "-i", target(), "sh", "-c", script]);
    children.add(child);
    const hash = createHash("sha256");
    let bytes = 0, stderr = "", timedOut = false;
    const timeout = setTimeout(() => { timedOut = true; child.kill("SIGKILL"); }, 20_000);
    const output = child[channel];
    output.on("data", data => { bytes += data.length; hash.update(data); });
    let resume;
    if (pause) { output.pause(); resume = setTimeout(() => output.resume(), pause); }
    child[channel === "stdout" ? "stderr" : "stdout"].on("data", data => { stderr = (stderr + data).slice(-8192); });
    child.stdin.on("error", () => {}); // EPIPE is reported by the result below.
    child.once("error", error => { clearTimeout(timeout); clearTimeout(resume); children.delete(child); reject(error); });
    child.stdin.end(payload);
    child.once("close", (code, signal) => {
      clearTimeout(timeout); clearTimeout(resume); children.delete(child);
      resolve({ round, mode: native ? "native" : "docker", code, signal, timedOut, bytes,
        expectedBytes: payload.length, exact: hash.digest("hex") === expected,
        elapsedMs: performance.now() - started, stderr });
    });
  });
  console.log(JSON.stringify(result, null, 2));
  assert.equal(result.timedOut, false, "Duplex exec stalled; the owned guest will be removed");
  assert.equal(result.code, exit, result.stderr);
  assert.equal(result.bytes, size);
  assert.equal(result.exact, true, "Duplex exec changed or lost bytes");
}
try {
  container = await cli(["create", "--name", name, "--label", label + "=" + owner,
    "--memory", "512m", "--entrypoint", "/bin/sleep", image, "300"]);
  await cli(["start", container]);
  const [details] = JSON.parse(await cli(["inspect", container]));
  assert.equal(details.Config.Labels[label], owner);
  assert.equal(details.Name, "/" + name);
  assert.equal(details.State.Running, true);
  for (let round = 1; round <= 5; round++) {
    await transfer(round, 5 * 1024 * 1024);
  }
  if (stress) {
    await transfer("empty EOF", 0);
    for (let round = 0; round < 3; round++) {
      const results = await Promise.allSettled(Array.from({ length: 4 }, (_, index) =>
        transfer(`concurrent ${round}/${index}`, 50 * 1024 * 1024)));
      for (const result of results) if (result.status === "rejected") throw result.reason;
    }
    const paused = transfer("paused reader", 50 * 1024 * 1024, { pause: 2000 })
      .then(() => null, error => error);
    await new Promise(resolve => setTimeout(resolve, 500));
    const started = performance.now();
    const probe = await execute(command, ["exec", target(), "printf", "responsive"],
      { ...options, timeout: 2000, killSignal: "SIGKILL" });
    assert.equal(probe.stdout, "responsive");
    console.log(JSON.stringify({ round: "unrelated exec while backpressured", elapsedMs: performance.now() - started }));
    const failure = await paused;
    if (failure) throw failure;
    await transfer("slow stdin reader", 20 * 1024 * 1024, { script: "sleep 1; cat" });
    await transfer("stderr duplex", 20 * 1024 * 1024, { script: "cat >&2", channel: "stderr" });
    await transfer("nonzero exit", 5 * 1024 * 1024, { script: "cat; exit 7", exit: 7 });
    const tty = await execute(command, ["exec", "-t", target(), "printf", "terminal-ok"], options);
    assert.equal(tty.stdout, "terminal-ok");
    const pidFile = "/tmp/dockair-stream-cancel-" + owner;
    const cancelled = spawn(command, ["exec", "-i", target(), "sh", "-c", `echo $$ > ${pidFile}; exec cat`]);
    children.add(cancelled);
    const closed = new Promise(resolve => cancelled.once("close", (code, signal) => resolve({ code, signal })));
    const deadline = setTimeout(() => cancelled.kill("SIGKILL"), 10_000);
    try {
      cancelled.stdout.pause(); cancelled.stderr.resume(); cancelled.stdin.on("error", () => {});
      cancelled.stdin.end(Buffer.alloc(50 * 1024 * 1024, 42));
      await new Promise(resolve => setTimeout(resolve, 500));
      const started = performance.now();
      const result = await execute(command, ["exec", target(), "sh", "-c",
        `p=$(cat ${pidFile}); test "$(cat /proc/$p/comm)" = cat && kill -KILL "$p" && printf cancelled`],
        { ...options, timeout: 2000, killSignal: "SIGKILL" });
      assert.equal(result.stdout, "cancelled");
      cancelled.stdout.resume();
      const status = await closed;
      assert.equal(status.signal, null, "Cancellation left the client stuck");
      assert.equal(status.code, 137);
      console.log(JSON.stringify({ round: "cancel backpressured process", elapsedMs: performance.now() - started }));
      const after = await execute(command, ["exec", target(), "printf", "responsive"],
        { ...options, timeout: 2000, killSignal: "SIGKILL" });
      assert.equal(after.stdout, "responsive");
    } finally {
      clearTimeout(deadline); cancelled.kill("SIGKILL"); children.delete(cancelled);
    }
  }
} finally {
  for (const child of children) child.kill("SIGKILL");
  if (container) {
    const [details] = JSON.parse(await cli(["inspect", container]));
    assert.equal(details.Config.Labels[label], owner, "Refusing to remove a guest with different ownership");
    await cli(["rm", "-f", container]);
  }
}

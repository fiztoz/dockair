import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdir, writeFile } from "node:fs/promises";
import { isAbsolute, join } from "node:path";
import { promisify } from "node:util";
import { assertDockairStatus, validateVerifyRoot, waitFor } from "../compose-watch/verify-lib.mjs";

const fixture = validateVerifyRoot(process.env, "compose-order");
await assertDockairStatus(fixture);
const [client, binary] = process.argv.slice(2);
assert.ok((client === "docker" && !binary) || (client === "dockair" && isAbsolute(binary)));
const project = "order-" + randomUUID().slice(0, 12);
const checkout = join(fixture.root, "checkout");
await mkdir(checkout);
const control = join(checkout, "control");
await mkdir(control);
const file = join(checkout, "compose.json");
const argumentsForClient = ["compose", ...(client === "dockair" ? ["--socket", fixture.socket] : []), "-f", file, "-p", project];
const label = client === "dockair" ? "com.dockair.compose" : "com.docker.compose";
const execute = promisify(execFile);
const options = {cwd: checkout, timeout: 65_000, maxBuffer: 1024 * 1024};
const docker = async (...args) => (await execute("docker", args, options)).stdout.trim();
const compose = (args, signal) => execute(binary ?? "docker", [...argumentsForClient, ...args], {...options, signal});
const bootFile = "/proc/sys/kernel/random/boot_id";
const bootPattern = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/;
let checks = 0;

function service(command, fields = {}) {
  return {image: "alpine:3.22", pull_policy: "never", network_mode: "none", cpus: 1, mem_limit: "256m",
    command: ["sh", "-ec", command], ...fields};
}
const edge = condition => ({condition});
const app = deps => service("cat " + bootFile + " >> /var/lib/consumer-boots; exec sleep 600", {depends_on: deps});
async function inventory() {
  const ids = (await docker("ps", "-aq", "--no-trunc", "--filter", "label=" + label + ".project=" + project))
    .split(/\s+/).filter(Boolean);
  if (!ids.length) return {};
  const result = {};
  for (const data of JSON.parse(await docker("inspect", ...ids))) {
    assert.equal(data.Config.Labels[label + ".project"], project);
    const role = data.Config.Labels[label + ".service"];
    const match = data.Name.match(new RegExp("^/" + project + "-" + role + "-([1-9][0-9]*)$"));
    assert.ok(match, "unexpected container name: " + data.Name);
    assert.match(data.Id, /^[a-f0-9]{64}$/);
    result[role + match[1]] = data;
  }
  return result;
}
async function guest(id, ...args) { return docker("exec", id, ...args); }
async function consumerBoots(data) {
  assert.equal(data.State.Running, true);
  const [current, ...boots] = (await guest(data.Id, "cat", bootFile, "/var/lib/consumer-boots")).split("\n");
  assert.match(current, bootPattern);
  assert.equal(boots.at(-1), current);
  return boots;
}
function exited(data, code) {
  assert.equal(data?.State.Status, "exited");
  assert.equal(data.State.Running, false);
  assert.equal(data.State.ExitCode, code);
}
async function down() {
  let failure;
  try { await compose(["down", "--volumes"]); } catch (error) { failure = error; }
  // A timed-out upstream client may have created a guest before it finished its operation.
  // inventory() verifies both the client-specific labels and exact project/role/replica name.
  for (const owned of Object.values(await inventory())) {
    await docker("rm", "-fv", owned.Id);
    failure ??= new Error("compose down left an owned guest: " + owned.Name);
  }
  assert.deepEqual(await inventory(), {});
  assert.equal(await docker("ps", "-aq"), "");
  assert.equal(await docker("volume", "ls", "-q"), "");
  if (failure) throw failure;
}

// Refuse a premature CLI result, and abort/reap the exact client on an assertion failure.
async function controlledUp(args, isHeld, release, checkError) {
  const abort = new AbortController();
  const result = compose(args, abort.signal).then(value => ({value}), error => ({error}));
  let held;
  try {
    await Promise.race([
      waitFor(async () => {
        const state = await inventory();
        await isHeld(state);
        held = state;
        return true;
      }, {label: "live workloads reached their unreleased gates", timeoutMs: 43_000, signal: abort.signal}),
      result.then(({error}) => { throw error ?? new Error("Compose returned before gate release"); }),
    ]);
    await release(held);
    const {error} = await result;
    if (checkError) checkError(error);
    else if (error) throw error;
    return held;
  } finally {
    abort.abort();
    await result;
  }
}
function consumerHasNotRun(data) {
  if (data) assert.equal(data.State.Status, "created", "consumer ran before its gate was released");
}
async function startedCase() {
  const token = randomUUID();
  const jobs = ["printf '%s\\n' " + token + "; exit 0", "printf '%s\\n' " + token + "; exit 23"];
  await writeFile(file, JSON.stringify({services: {
    gate: service("exec sleep 600", {healthcheck: {test: ["CMD", "test", "-f", "/var/lib/released"],
      interval: "1s", timeout: "1s", retries: 120}}),
    quickpass: service(jobs[0]), quickfail: service(jobs[1]),
    app: app({gate: edge("service_healthy"), quickpass: edge("service_started"), quickfail: edge("service_started")}),
  }}));
  try {
    const first = await controlledUp(["up", "-d"], async rows => {
      assert.equal(rows.gate1?.State.Running, true);
      exited(rows.quickpass1, 0);
      exited(rows.quickfail1, 23);
      consumerHasNotRun(rows.app1);
      assert.equal(await docker("logs", rows.quickpass1.Id), token);
      assert.equal(await docker("logs", rows.quickfail1.Id), token);
    }, rows => guest(rows.gate1.Id, "touch", "/var/lib/released"));
    const rows = await inventory();
    exited(rows.quickpass1, 0);
    exited(rows.quickfail1, 23);
    assert.deepEqual(Object.keys(rows).sort(), ["app1", "gate1", "quickfail1", "quickpass1"]);
    for (const role of ["quickpass1", "quickfail1", "gate1"]) assert.equal(rows[role].Id, first[role].Id);
    const boots = await consumerBoots(rows.app1);
    assert.equal(boots.length, 1);
    checks++;
    console.log("started edges admitted the live consumer after both exits", JSON.stringify({
      quickpass: rows.quickpass1.Id, exitPass: 0, quickfail: rows.quickfail1.Id, exitFail: 23, app: rows.app1.Id, boots}));
    await assert.rejects(compose(["up", "-d", "--wait"]), error => {
      assert.ok(Number.isInteger(error.code) && error.code !== 0 && !error.killed, "expected a readiness failure");
      assert.match(error.stderr, /quick(?:pass|fail)/i);
      assert.match(error.stderr, /exited|not running|not healthy/i);
      return true;
    });
    const after = await inventory();
    assert.equal(after.app1.Id, rows.app1.Id);
    assert.deepEqual(await consumerBoots(after.app1), boots);
    checks++;
    console.log("independent whole-project wait rejected an exited ordinary service; same consumer is still serving");
  } finally { await down(); }
}

async function completedCase(code) {
  const tokens = [randomUUID(), randomUUID()];
  const release = join(control, "release");
  await writeFile(release, "held\n");
  await writeFile(file, JSON.stringify({services: {
    migrate: service("cat " + bootFile + " >> /var/lib/migration-boots; "
      + "while ! cmp -s /var/lib/ticket /control/release; do sleep 0.1; done; exit " + code,
      {deploy: {replicas: 2}, volumes: ["./control:/control:ro"]}),
    app: app({migrate: edge("service_completed_successfully")}),
  }}));
  try {
    const first = await controlledUp(["up", "-d", "--wait"], async rows => {
      for (const role of ["migrate1", "migrate2"]) {
        assert.equal(rows[role]?.State.Running, true);
        const boot = await guest(rows[role].Id, "cat", "/var/lib/migration-boots");
        assert.match(boot, bootPattern);
      }
      consumerHasNotRun(rows.app1);
    }, async rows => {
      for (const [index, token] of tokens.entries()) {
        const id = rows["migrate" + (index + 1)].Id;
        await guest(id, "sh", "-ec", 'echo "$1" > /var/lib/ticket', "--", token);
        assert.equal(await guest(id, "cat", "/var/lib/ticket"), token);
      }
      await writeFile(release, tokens[1] + "\n");
    }, code !== 0 ? error => {
      assert.ok(Number.isInteger(error?.code) && error.code !== 0 && !error.killed, "expected a dependency failure");
      assert.match(error.stderr, /migrate/i);
      assert.match(error.stderr, new RegExp("\\b" + code + "\\b"));
    } : undefined);
    const rows = await inventory();
    const running = rows.migrate1.Id, completed = rows.migrate2.Id;
    assert.equal(running, first.migrate1.Id);
    assert.equal(completed, first.migrate2.Id);
    assert.equal(rows.migrate1.State.Running, true);
    exited(rows.migrate2, code);
    const survivor = await guest(running, "cat", bootFile);
    if (code !== 0) {
      consumerHasNotRun(rows.app1);
      assert.deepEqual(Object.keys(rows).filter(key => key !== "app1").sort(), ["migrate1", "migrate2"]);
      checks++;
      console.log("required completion rejected the nonzero replica before app execution", JSON.stringify({
        running, survivor, completed, exit: code, consumer: rows.app1?.State.Status ?? "absent"}));
      return;
    }
    assert.deepEqual(Object.keys(rows).sort(), ["app1", "migrate1", "migrate2"]);
    const boots = await consumerBoots(rows.app1);
    assert.equal(boots.length, 1);
    checks++;
    console.log("project wait admitted app while replica 1 was held and replica 2 completed", JSON.stringify({
      running, survivor, completed, exit: 0, app: rows.app1.Id, boots}));

    await compose(["stop", "app"]);
    const stopped = await inventory();
    assert.equal(stopped.app1.Id, rows.app1.Id);
    assert.equal(stopped.app1.State.Running, false);
    await compose(["start", "--wait"]);
    const after = await inventory();
    for (const role of Object.keys(rows)) assert.equal(after[role].Id, rows[role].Id);
    assert.equal(after.migrate1.State.Running, true);
    assert.equal(await guest(running, "cat", bootFile), survivor);
    exited(after.migrate2, 0);
    const nextBoots = await consumerBoots(after.app1);
    assert.equal(nextBoots.length, 2);
    assert.equal(nextBoots[0], boots[0]);
    assert.notEqual(nextBoots[1], nextBoots[0]);
    checks++;
    console.log("same-container start --wait passed with replica 1 still held", JSON.stringify({survivor, nextBoots}));
  } finally { await down(); }
}
assert.equal(await docker("ps", "-aq"), "");
await startedCase();
await completedCase(0);
await completedCase(19);
assert.equal(checks, 5);
console.log("compose-order-ok client=" + client + " checks=" + checks);

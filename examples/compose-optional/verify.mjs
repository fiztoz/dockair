import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdir, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { promisify } from "node:util";
import { assertDockairStatus, validateVerifyRoot, waitFor } from "../compose-watch/verify-lib.mjs";

const fixture = validateVerifyRoot(process.env, "compose-optional");
await assertDockairStatus(fixture);
const [binary] = process.argv.slice(2);
assert.ok(binary?.startsWith("/"), "the native harness must supply its signed DockAir executable");
const project = "optional-" + randomUUID().slice(0, 12);
const checkout = join(fixture.root, "checkout");
const control = join(checkout, "control");
const mode = join(control, "mode");
const yaml = join(checkout, "compose.yaml");
const failed = project + "-blocked";
const ready = project + "-ready";
await mkdir(control, { recursive: true, mode: 0o700 });
await writeFile(mode, failed + "\n");
const healthFile = join(control, "healthy");
await writeFile(healthFile, "no\n");
// Stock Alpine's BusyBox nc supports a persistent Linux TCP listener with an executable per connection.
const reply = ["#!/bin/sh", "IFS= read -r request", 'printf "%s:%s\\n" ' + project + ' "$request"'].join("\n");
const listener = "cat > /tmp/reply <<'REPLY'\n" + reply + "\nREPLY\nchmod 700 /tmp/reply\nexec nc -ll -p 8129 -e /tmp/reply";
const service = (name, edges, profile = "") => `
  ${name}:
    <<: *stock
    ${profile}
    depends_on: ${JSON.stringify(edges)}
    volumes: ["journal:/journal:ro"]
    command: ${JSON.stringify(["sh", "-ec", "echo " + project + "-" + name + " > /tmp/served; exec sleep 600"])}
`;
const edge = required => ({ condition: "service_completed_successfully", required });
await writeFile(yaml, `x-stock: &stock
  image: alpine:3.22
  pull_policy: never
  network_mode: none
  cpus: 1
  mem_limit: 256m
services:
  migrate:
    <<: *stock
    volumes: ["./control:/control:ro", "journal:/journal"]
    command: ${JSON.stringify(["sh", "-ec", "cat /control/mode >> /journal/attempts; grep -Fxq " + ready + " /control/mode || exit 23"])}
  backend:
    <<: *stock
    profiles: [health]
    command: ["sleep", "600"]
    volumes: ["./control:/control:ro"]
    healthcheck:
      test: ["CMD", "grep", "-Fxq", "yes", "/control/healthy"]
      interval: 1s
      timeout: 1s
      retries: 1
  healthapp:
    <<: *stock
    profiles: [health]
    depends_on:
      backend: { condition: service_healthy, required: false }
    command: ${JSON.stringify(["sh", "-ec", listener.replaceAll("$", () => "$$")])}
  metrics:
    <<: *stock
    profiles: [metrics]
    command: ["sleep", "600"]
${service("app", { migrate: edge(false), metrics: { condition: "service_started", required: false } })}
${service("strict", { migrate: edge(true) }, "profiles: [strict]")}
volumes:
  journal:
    driver: local
    driver_opts: { type: directory }
`);
const execute = promisify(execFile);
const opts = { cwd: checkout, timeout: 90_000, maxBuffer: 1024 * 1024 };
const docker = async (...args) => (await execute("docker", args, opts)).stdout;
const options = ["compose", "--socket", fixture.socket, "-f", yaml, "-p", project];
const compose = (...args) => execute(binary, [...options, ...args], opts);
const exec = (id, ...args) => docker("exec", id, ...args);
const ids = async () => (await docker("ps", "-aq", "--no-trunc")).trim().split(/\s+/).filter(Boolean).sort();
const get = async name => {
  const [container] = JSON.parse(await docker("inspect", "--type", "container", project + "-" + name + "-1"));
  assert.equal(container.Config.Labels["com.dockair.compose.project"], project);
  assert.equal(container.Config.Labels["com.dockair.compose.service"], name);
  assert.match(container.Id, /^[a-f0-9]{64}$/);
  return container;
};
async function expectFailedWait(name, reason = /migrate.*exited with code 23/) {
  try { await compose("up", "-d", "--wait", name); }
  catch (error) {
    assert.ok(Number.isInteger(error.code) && error.code !== 0 && !error.killed, "expected a Compose failure, not a timeout");
    const errors = error.stderr.split("\n").filter(line => !/warning:/i.test(line));
    assert.match(errors.join("\n"), reason);
    return error.stderr;
  }
  assert.fail("an unready active dependency must fail up --wait " + name);
}
async function requestFromConsumer(id) {
  const nonce = randomUUID();
  const send = 'printf "%s\\n" "$1" | nc -w 3 127.0.0.1 8129';
  await waitFor(async () => {
    try { return (await exec(id, "sh", "-ec", send, "--", nonce)) === project + ":" + nonce + "\n"; }
    catch { return false; }
  }, { label: "optional consumer answers a fresh TCP request", timeoutMs: 12_000 });
  return nonce;
}
async function checkJob(code, id) {
  const job = await get("migrate");
  assert.equal(job.State.Status, "exited");
  assert.equal(job.State.ExitCode, code);
  if (id) assert.equal(job.Id, id, "the next attempt must use the original migration container");
  return job.Id;
}

assert.deepEqual(await ids(), []);
assert.equal((await docker("volume", "ls", "-q")).trim(), "");
try {
  const full = JSON.parse(await docker("compose", "-f", yaml, "-p", project, "config", "--format", "json"));
  assert.equal(full["x-stock"]?.image, "alpine:3.22", "stock normalizer should preserve the project extension");
  assert.deepEqual(Object.keys(full.services).sort(), ["app", "migrate"]);
  assert.equal(full.services.app.depends_on.migrate.required, false);
  if (full.services.app.depends_on.metrics) assert.equal(full.services.app.depends_on.metrics.required, false);
  console.log("inactive optional profile edge retained by normalizer:", Boolean(full.services.app.depends_on.metrics));

  // Ordinary up tolerates the failed job at this dependency edge. Neither inactive service should be created.
  const first = await compose("up", "-d");
  assert.match(first.stderr, /Warning: optional dependency migrate for app: .*exited with code 23/i);
  const job = await checkJob(23);
  const app = await get("app");
  assert.equal(app.State.Running, true);
  assert.deepEqual(await ids(), [app.Id, job].sort());
  assert.equal(await exec(app.Id, "cat", "/tmp/served"), project + "-app\n");
  const firstBoot = await exec(app.Id, "cat", "/proc/sys/kernel/random/boot_id");
  assert.equal(await exec(app.Id, "cat", "/journal/attempts"), failed + "\n");

  // Project-wide --wait reports the failed active job after the optional app is allowed to run.
  await compose("stop", "app");
  assert.equal((await get("app")).State.Running, false);
  const waitDiagnostic = await expectFailedWait("app");
  assert.match(waitDiagnostic, /Warning: optional dependency migrate for app:/i);
  const resumed = await get("app");
  assert.equal(resumed.Id, app.Id);
  assert.equal(resumed.State.Running, true);
  const boot = await exec(app.Id, "cat", "/proc/sys/kernel/random/boot_id");
  assert.notEqual(boot, firstBoot, "the optional app must start before the independent --wait failure");
  assert.equal(await exec(app.Id, "cat", "/tmp/served"), project + "-app\n");
  await expectFailedWait("strict");
  await checkJob(23, job);
  assert.deepEqual(await ids(), [app.Id, job].sort(), "the required consumer must not have started");
  assert.equal(await exec(app.Id, "cat", "/journal/attempts"), (failed + "\n").repeat(3));

  await writeFile(mode, ready + "\n");
  await compose("up", "-d", "--wait", "strict");
  await checkJob(0, job);
  const strict = await get("strict");
  assert.equal(strict.State.Running, true);
  assert.equal(await exec(strict.Id, "cat", "/tmp/served"), project + "-strict\n");
  await compose("up", "-d", "--wait", "app");
  await checkJob(0, job);
  assert.deepEqual(await ids(), [app.Id, strict.Id, job].sort());
  assert.equal(await exec(app.Id, "cat", "/proc/sys/kernel/random/boot_id"), boot);
  const attempts = (failed + "\n").repeat(3) + (ready + "\n").repeat(2);
  assert.equal(await exec(app.Id, "cat", "/journal/attempts"), attempts);
  assert.equal(await exec(strict.Id, "cat", "/journal/attempts"), attempts);
  console.log(JSON.stringify({ job, optional: app.Id, required: strict.Id, attempts: attempts.trim().split("\n") }));

  await compose("--profile", "*", "down", "--volumes");
  assert.deepEqual(await ids(), []);
  assert.equal((await docker("volume", "ls", "-q")).trim(), "");
  const unhealthy = await compose("up", "-d", "healthapp");
  assert.match(unhealthy.stderr, /Warning: optional dependency backend for healthapp: .*backend is unhealthy/i);
  const backend = await get("backend");
  assert.equal(backend.State.Health.Status, "unhealthy");
  const consumer = await get("healthapp");
  const beforeRequest = await requestFromConsumer(consumer.Id);
  const consumerBoot = await exec(consumer.Id, "cat", "/proc/sys/kernel/random/boot_id");
  const healthWait = await expectFailedWait("healthapp", /backend is unhealthy/);
  assert.match(healthWait, /Warning: optional dependency backend for healthapp:/i);
  assert.equal((await get("backend")).State.Health.Status, "unhealthy");
  const afterWaitRequest = await requestFromConsumer(consumer.Id);
  await writeFile(healthFile, "yes\n");
  await waitFor(async () => (await get("backend")).State.Health.Status === "healthy",
    { label: "backend transitions to healthy", timeoutMs: 20_000 });
  await compose("up", "-d", "--wait", "healthapp");
  assert.deepEqual(await ids(), [backend.Id, consumer.Id].sort());
  assert.equal(await exec(consumer.Id, "cat", "/proc/sys/kernel/random/boot_id"), consumerBoot);
  const recoveredRequest = await requestFromConsumer(consumer.Id);
  console.log(JSON.stringify({ backend: backend.Id, consumer: consumer.Id, beforeRequest, afterWaitRequest, recoveredRequest }));
} finally {
  await compose("--profile", "*", "down", "--volumes");
  assert.deepEqual(await ids(), []);
  assert.equal((await docker("volume", "ls", "-q")).trim(), "");
}
console.log("compose-optional-dependencies-ok");

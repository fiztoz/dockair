import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { appendFile, mkdir, readFile, rename, rm, stat, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { promisify } from "node:util";
import { httpJson, spawnWatch, terminateWatch, waitFor } from "./verify-lib.mjs";

// Invoked by the native Swift fixture, which creates the checkout, socket and private Docker config.
const [mode, root, project, dockair] = process.argv.slice(2);
assert.ok(["sync", "rebuild"].includes(mode));
assert.match(root, /^\/private\/tmp\/dockair-test-[a-f0-9]{12}$/);
assert.match(project, /^dockairwatch-[a-f0-9]{12}$/);
assert.equal((await readFile(join(root, "watch-project"), "utf8")), project);
const checkout = join(root, "checkout");
const socket = join(root, "docker.sock");
assert.equal(process.env.DOCKER_HOST, "unix://" + socket);
assert.equal(process.env.DOCKER_CONFIG, join(root, "client"));
assert.ok((await stat(socket)).isSocket());
const compose = ["compose", "--socket", socket, "-p", project, "-f", join(checkout, "compose.yaml")];
const service = mode === "sync" ? "app" : "web";
const name = project + "-" + service + "-1";
const run = promisify(execFile);
const command = async (program, args, timeout = 20_000) =>
  (await run(program, args, { cwd: checkout, timeout, maxBuffer: 256 * 1024 })).stdout.trim();
const docker = (...args) => command("docker", args);
const projectContainers = () => docker("ps", "-aq", "--filter", "label=com.dockair.compose.project=" + project);
const started = Date.now();
const report = message => console.log(((Date.now() - started) / 1000).toFixed(2) + "s " + message);
let watch;
let aborted;
const onSignal = () => aborted?.abort(new Error("native verifier interrupted"));

async function startWatch(...flags) {
  aborted = new AbortController();
  watch = spawnWatch([...compose, "watch", ...flags], {
    cwd: checkout, env: process.env, executable: dockair, logLimit: mode === "rebuild" ? 128 * 1024 : 16 * 1024,
  });
  assert.ok(await watch.spawned, "dockair watch failed to start");
  watch.child.once("exit", (code, signal) => aborted.abort(new Error("watch exited: " + (signal ?? code))));
  await waitFor(() => watch.log.text().includes("Watching " + project + " for changes"), {
    timeoutMs: 120_000, label: "watch readiness", signal: aborted.signal,
  });
}

async function interrupt() {
  assert.deepEqual(await terminateWatch(watch.child, { signal: "SIGINT" }), { code: 0, signal: null, escalated: false });
  watch = undefined;
}

async function runningContainer(replica, expectedService) {
  const [data] = JSON.parse(await docker("inspect", replica));
  assert.equal(data.Name, "/" + replica);
  assert.equal(data.Config.Labels["com.dockair.compose.project"], project);
  assert.equal(data.Config.Labels["com.dockair.compose.service"], expectedService);
  assert.equal(data.State.Running, true, replica + " is not running");
  assert.ok(Date.parse(data.State.StartedAt) > 0, replica + " has no observed start time: " + data.State.StartedAt);
  return data;
}

async function initialSnapshot(read, label) {
  let value;
  await waitFor(async () => {
    value = await read();
    return true;
  }, { label, signal: aborted.signal });
  return value;
}

async function inspect(replica = name) {
  const data = await runningContainer(replica, service);
  const [binding] = data.NetworkSettings.Ports[(mode === "sync" ? "8090" : "8080") + "/tcp"];
  assert.equal(binding.HostIp, "127.0.0.1");
  assert.match(binding.HostPort, /^[1-9][0-9]{0,4}$/);
  return { id: data.Id, image: data.Image, started: data.State.StartedAt, url: "http://127.0.0.1:" + binding.HostPort + "/" };
}

async function waitSnapshot(url, label, predicate) {
  let page;
  await waitFor(async () => {
    page = await httpJson(url, { timeoutMs: 2500 });
    return predicate(page);
  }, { label, signal: aborted.signal });
  return page;
}

// Keep the intentionally failing lint hook in this disposable checkout.
const lintInput = join(checkout, "watch/lint");
async function addLintHook() {
  await mkdir(lintInput);
  await writeFile(join(lintInput, "accepted.txt"), "lint passed\n");
  await appendFile(join(checkout, "compose.yaml"), `
        - action: sync+exec
          path: ./watch/lint
          target: /tmp/lint-input
          initial_sync: true
          exec:
            command: [sh, -c, 'test ! -e /tmp/lint-input/rejected.txt && cat /tmp/lint-input/accepted.txt > /tmp/app/lint-receipt.txt']
`);
}

async function verifySync() {
  const initial = await initialSnapshot(inspect, "initial running sync service");
  const dir = join(checkout, "watch/content");
  const message = join(dir, "message.txt");
  const first = await waitSnapshot(initial.url, "initial inotify snapshot",
    p => p.inotify && p.content["message.txt"]?.text === "compose-watch-v1\n");
  assert.equal(JSON.parse(await docker("exec", name, "cat", "/tmp/config/config.json")).revision, 1);
  assert.equal(first.content["local.ignored"], undefined);
  await docker("exec", name, "test", "!", "-e", "/tmp/app/local.ignored");
  report("initial sync, inotify and published HTTP verified for " + initial.id + " at " + initial.url);
  await docker("exec", name, "sh", "-c", "echo guest-only > /tmp/app/local.ignored");
  await writeFile(join(dir, "local.ignored"), "host-only\n");
  await writeFile(message, "ordinary\n");
  await waitSnapshot(initial.url, "ordinary edit", p => p.content["message.txt"]?.text === "ordinary\n" && p.events > first.events);
  const atomic = join(dir, "atomic.ignored");
  await writeFile(atomic, "atomic\n");
  await rename(atomic, message);
  await waitSnapshot(initial.url, "atomic save", p => p.content["message.txt"]?.text === "atomic\n");
  const renamed = join(dir, "renamed.txt");
  await rename(message, renamed);
  await waitSnapshot(initial.url, "renamed file", p => !p.content["message.txt"] && p.content["renamed.txt"]?.text === "atomic\n");
  await rm(renamed);
  const afterDelete = await waitSnapshot(initial.url, "deleted file", p => !p.content["renamed.txt"]);
  assert.equal(afterDelete.boot, first.boot);
  assert.deepEqual(await inspect(), initial);
  assert.equal(await docker("exec", name, "cat", "/tmp/app/local.ignored"), "guest-only");
  report("edit, atomic save, rename, delete and ignored guest canary verified on the same process");

  await writeFile(join(checkout, "watch/hook.txt"), "edited-hook\n");
  const hooked = await waitSnapshot(initial.url, "sync+exec receipt",
    p => p.content["receipt.txt"]?.text === "1000\nedited-hook\n");
  assert.equal(hooked.boot, first.boot);
  report("sync+exec produced the edited-file receipt as UID 1000 without restarting");
  const rejected = join(lintInput, "rejected.txt");
  await writeFile(rejected, "rejected by lint\n");
  await waitFor(() => watch.log.text().includes("Watch action failed for " + service), {
    label: "lint hook failure", signal: aborted.signal,
  });
  assert.equal(await docker("exec", name, "cat", "/tmp/lint-input/rejected.txt"), "rejected by lint");
  assert.equal((await httpJson(initial.url)).content["lint-receipt.txt"], undefined);
  await rm(rejected);
  const recovered = await waitSnapshot(initial.url, "successful lint hook after host deletion",
    p => p.content["lint-receipt.txt"]?.text === "lint passed\n");
  await docker("exec", name, "test", "!", "-e", "/tmp/lint-input/rejected.txt");
  assert.equal(recovered.boot, first.boot);
  report("deleting the rejected host file removed its guest copy and retried the failed lint hook");
  await writeFile(join(checkout, "watch/config/config.json"), '{"revision":2}\n');
  const reconfigured = await waitSnapshot(initial.url, "sync+restart", p => p.boot !== first.boot && p.config.value?.revision === 2);
  await writeFile(join(checkout, "watch/restart.txt"), "restart this service\n");
  const restarted = await waitSnapshot(initial.url, "restart", p => p.boot !== reconfigured.boot && p.config.value?.revision === 2);
  assert.equal((await inspect()).id, initial.id);
  report("sync+restart and restart changed application boot tokens " + [first.boot, reconfigured.boot, restarted.boot].join(" -> "));
  await interrupt();
  assert.equal((await httpJson(initial.url)).boot, restarted.boot);
  await startWatch("--no-up", service);
  await writeFile(message, "reattached\n");
  const reattached = await waitSnapshot(initial.url, "edit after --no-up", p => p.content["message.txt"]?.text === "reattached\n");
  assert.equal(reattached.boot, restarted.boot);
  await interrupt();
  assert.equal((await httpJson(initial.url)).boot, restarted.boot);
  assert.equal((await inspect()).id, initial.id);
  report("SIGINT exited cleanly twice; --no-up reattached to the original service and HTTP remained available");
}

async function body(url) {
  const result = await fetch(url, { signal: AbortSignal.timeout(2500) });
  assert.ok(result.ok);
  return (await result.text()).trim();
}

async function verifyRebuild() {
  const source = join(checkout, "web/index.html");
  const replicas = [name, project + "-web-2"];
  const inspectBoth = () => Promise.all(replicas.map(replica => inspect(replica)));
  const dependency = async () => {
    const item = await runningContainer(project + "-support-1", "support");
    return [item.Id, item.State.StartedAt, await docker("exec", item.Id, "cat", "/proc/sys/kernel/random/boot_id")];
  };
  const [first, support] = await initialSnapshot(() => Promise.all([inspectBoth(), dependency()]),
    "both original replicas and their dependency to have running start times");
  assert.equal(new Set(first.map(item => item.url)).size, 2);
  assert.equal(new Set([...first.map(item => item.id), support[0]]).size, 3);
  assert.equal(first[0].image, first[1].image);
  const serves = async (items, text) => (await Promise.all(items.map(item => body(item.url)))).every(value => value === text);
  await waitFor(() => serves(first, "First checkout"), { label: "initial HTTP on both replicas", signal: aborted.signal });
  await rm(source);
  await waitFor(() => watch.log.text().includes("Watch action failed for"), { label: "failed rebuild", signal: aborted.signal });
  assert.deepEqual(await inspectBoth(), first);
  assert.deepEqual(await dependency(), support);
  assert.ok(await serves(first, "First checkout"));
  report("failed COPY preserved both original HTTP replicas and their running dependency");
  await writeFile(source, "Recovered checkout\n");
  let rebuilt;
  await waitFor(async () => {
    rebuilt = await inspectBoth();
    return rebuilt.every((item, i) => item.id !== first[i].id && item.image !== first[i].image) &&
      rebuilt[0].image === rebuilt[1].image && await serves(rebuilt, "Recovered checkout") &&
      watch.log.text().includes("Rebuilt web");
  }, { timeoutMs: 120_000, label: "both rebuilt HTTP replicas serving the edited checkout", signal: aborted.signal });
  const output = watch.log.text();
  assert.equal(output.split("\n").filter(line => line === "Rebuilding web").length, 2, "one failed attempt and one recovery");
  assert.equal(output.split("\n").filter(line => line === "Rebuilt web").length, 1);
  await interrupt();
  assert.deepEqual(await inspectBoth(), rebuilt);
  assert.deepEqual(await dependency(), support);
  assert.equal(new Set(rebuilt.map(item => item.url)).size, 2);
  assert.equal((await projectContainers()).split(/\s+/).length, 3);
  assert.ok(await serves(rebuilt, "Recovered checkout"));
  report("one successful Watch rebuild served the corrected image from both replicas after SIGINT: " +
    JSON.stringify({ before: first, after: rebuilt, dependency: support }));
}

assert.equal(await projectContainers(), "");
process.once("SIGINT", onSignal);
process.once("SIGTERM", onSignal);
try {
  if (mode === "sync") {
    await addLintHook();
    await startWatch();
    await verifySync();
  } else {
    const overlay = join(checkout, "watch-verifier.yaml");
    await writeFile(overlay, `services:
  web:
    depends_on: [support]
    mem_limit: 256m
    cpus: 1
  support:
    image: python:3.12-alpine
    pull_policy: never
    network_mode: none
    mem_limit: 256m
    cpus: 1
    command: ["sleep", "3600"]
`);
    compose.push("-f", overlay);
    await command(dockair, [...compose, "up", "-d", "--wait", "--build", "--scale", "web=2"], 120_000);
    await startWatch("--no-up", "web");
    await verifyRebuild();
  }
} catch (error) {
  if (watch) console.error(watch.log.text());
  throw error;
} finally {
  try {
    if (watch) await terminateWatch(watch.child);
    await command(dockair, [...compose, "down"], 90_000);
    assert.equal(await projectContainers(), "");
  } finally {
    process.removeListener("SIGINT", onSignal);
    process.removeListener("SIGTERM", onSignal);
  }
}

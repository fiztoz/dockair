import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdir, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { promisify } from "node:util";
import { assertDockairStatus, spawnWatch, terminateWatch, validateVerifyRoot, waitFor } from "../compose-watch/verify-lib.mjs";

const fixture = validateVerifyRoot(process.env, "compose-restart");
await assertDockairStatus(fixture);
const [binary, buildOption] = process.argv.slice(2);
assert.ok(binary && (!buildOption || buildOption === "--build"));
const build = buildOption === "--build";
const project = "restart-" + randomUUID().slice(0, 12);
const checkout = join(fixture.root, "checkout");
const file = join(checkout, "compose.json");
const options = ["compose", "--socket", fixture.socket, "-p", project, "-f", file];
const image = "dockair.invalid/" + project + ":dev";
const owner = randomUUID();
const ownerLabel = "com.dockair.tests.restart.owner";
const initialMarker = randomUUID();
const services = ["foundation", "provider", "follower", "observer", "held"];
const name = service => project + "-" + service + "-1";
await mkdir(join(checkout, "image"), {recursive: true});

async function writeModel(revision) {
  const definitions = Object.fromEntries(services.map(service => [service, {
    image: "alpine:3.22", pull_policy: "never", network_mode: "none", cpus: 1, mem_limit: "256m",
    command: ["sh", "-ec", "mkdir -p /var/lib/dockair-restart && cat /proc/sys/kernel/random/boot_id >> "
      + "/var/lib/dockair-restart/" + service + " && exec sleep 1800"],
  }]));
  const rules = [
    {action: "restart", path: "./restart.txt"},
    {action: "sync+restart", path: "./sync.txt", target: "/var/lib/dockair-restart/sync.txt"},
  ];
  if (build) {
    definitions.provider.image = image;
    definitions.provider.build = {context: "./image", network: "none"};
    rules.push({action: "rebuild", path: "./image/revision"});
  }
  definitions.provider.develop = {watch: rules};
  definitions.provider.environment = {RESTART_REVISION: revision};
  definitions.provider.depends_on = ["foundation"];
  definitions.follower.depends_on = {provider: {condition: "service_started", restart: true}};
  definitions.observer.depends_on = {provider: {condition: "service_started", restart: false}};
  await writeFile(file, JSON.stringify({services: definitions}));
}
const execute = promisify(execFile);
async function run(command, args) {
  const result = await execute(command, args, {cwd: checkout, timeout: 120_000, maxBuffer: 2 * 1024 * 1024});
  return result.stdout.trim();
}
const docker = (...args) => run("docker", args);
const compose = (...args) => run(binary, [...options, ...args]);
async function snapshot() {
  const entries = JSON.parse(await docker("inspect", ...services.map(name)));
  const states = {};
  for (const service of services) {
    const entry = entries.find(item => item.Name === "/" + name(service));
    assert.equal(entry?.Config.Labels["com.dockair.compose.project"], project);
    assert.equal(entry.Config.Labels["com.dockair.compose.service"], service);
    const state = {id: entry.Id, image: entry.Image, running: entry.State.Running};
    assert.match(state.id, /^[a-f0-9]{64}$/);
    assert.match(state.image, /^sha256:[a-f0-9]{64}$/);
    if (state.running) {
      const data = await docker("exec", state.id, "cat", "/proc/sys/kernel/random/boot_id", "/var/lib/dockair-restart/" + service);
      const [boot, ...starts] = data.split("\n");
      assert.match(boot, /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/);
      assert.equal(starts.at(-1), boot, service + " must have recorded the current Linux boot");
      assert.equal(new Set(starts).size, starts.length, service + " must record each boot once");
      Object.assign(state, {boot, starts});
    }
    states[service] = state;
  }
  return states;
}

// The guest startup ledger also catches an accidental second restart between observations.
function verifyTransition(before, after, {restart = [], replace = [], rebuild = [], stop = []}) {
  for (const service of services) {
    const old = before[service], current = after[service];
    if (restart.includes(service)) {
      assert.equal(current.id, old.id, service + " changed container ID on restart");
      assert.equal(current.image, old.image, service + " changed image on restart");
      assert.notEqual(current.boot, old.boot, service + " did not reboot");
      assert.deepEqual(current.starts, [...old.starts, current.boot], service + " should restart exactly once");
    } else if (replace.includes(service) || rebuild.includes(service)) {
      assert.notEqual(current.id, old.id, service + " did not get a new container");
      assert.notEqual(current.boot, old.boot, service + " did not get a new guest boot");
      assert.deepEqual(current.starts, [current.boot], service + " should start fresh");
      if (rebuild.includes(service)) assert.notEqual(current.image, old.image, service + " used old image");
      else assert.equal(current.image, old.image, service + " unexpectedly changed image");
    } else if (stop.includes(service)) {
      assert.deepEqual(current, {id: old.id, image: old.image, running: false}, service + " should be stopped");
    } else {
      assert.deepEqual(current, old, service + " unexpectedly changed");
    }
  }
}

let watch, last;
async function startWatch(...selection) {
  watch = spawnWatch([...options, "watch", "--no-up", ...selection], {cwd: checkout, env: process.env, executable: binary});
  assert.ok(await watch.spawned);
  await waitFor(() => watch.log.text().includes("Watching " + project), {label: "Watch readiness", timeoutMs: 45_000});
}
async function expectTransition(label, changes, {timeoutMs = 45_000} = {}) {
  let observed;
  await waitFor(async () => {
    observed = await snapshot();
    verifyTransition(last, observed, changes);
    return true;
  }, {timeoutMs, intervalMs: 400, label});
  last = observed;
  console.log(label + " passed", JSON.stringify(Object.fromEntries(["provider", "follower"].map(service =>
    [service, {id: last[service].id, boot: last[service].boot, starts: last[service].starts.length}]))));
}
async function stopWatch() {
  if (!watch) return;
  const result = await terminateWatch(watch.child, {signal: "SIGINT"});
  watch = undefined;
  assert.equal(result.escalated, false);
  assert.equal(result.code, 0);
}
async function findBuildImages() {
  return (await docker("image", "ls", "--filter", "reference=" + image, "--format", "{{.Repository}}:{{.Tag}}"))
    .split("\n").filter(tag => tag === image);
}
await writeModel("first");
await writeFile(join(checkout, "restart.txt"), "initial\n");
await writeFile(join(checkout, "sync.txt"), "initial\n");
if (build) {
  assert.deepEqual(await findBuildImages(), []);
  await writeFile(join(checkout, "image/revision"), initialMarker + "\n");
  await writeFile(join(checkout, "image/Dockerfile"), [
    "FROM scratch", "ADD rootfs.tar /", "COPY revision /restart-build-marker", "LABEL " + ownerLabel + "=" + owner, "",
  ].join("\n"));
}
try {
  if (build) {
    // A private export of the cached stock Alpine supplies the scratch build. No registry base is resolved.
    await compose("up", "-d", "--wait", "foundation");
    await docker("export", "--output", join(checkout, "image/rootfs.tar"), name("foundation"));
  }
  await compose("up", "-d", "--wait", ...(build ? ["--build"] : []));
  last = await snapshot();
  for (const service of services) {
    assert.equal(last[service].running, true);
    assert.deepEqual(last[service].starts, [last[service].boot], service + " should start with its own clean ledger");
  }
  if (build) assert.equal(await docker("exec", last.provider.id, "cat", "/restart-build-marker"), initialMarker);
  await writeModel("second");
  await compose("up", "-d", "--wait");
  await expectTransition("up provider recreate", {replace: ["provider"], restart: ["follower"]});
  assert.equal(await docker("exec", last.provider.id, "printenv", "RESTART_REVISION"), "second");
  await compose("up", "-d", "--wait");
  await expectTransition("unchanged up", {});
  await compose("stop", "held");
  await expectTransition("held service stopped", {stop: ["held"]});
  await compose("restart", "provider");
  await expectTransition("explicit restart", {restart: ["provider", "follower"]});
  await compose("restart", "--no-deps", "provider");
  await expectTransition("explicit restart --no-deps", {restart: ["provider"]});

  await startWatch();
  await expectTransition("watch --no-up attachment", {});
  await writeFile(join(checkout, "restart.txt"), randomUUID() + "\n");
  await expectTransition("Watch restart", {restart: ["provider", "follower"]});
  const sync = randomUUID();
  await writeFile(join(checkout, "sync.txt"), sync + "\n");
  await expectTransition("Watch sync+restart", {restart: ["provider", "follower"]});
  assert.equal(await docker("exec", last.provider.id, "cat", "/var/lib/dockair-restart/sync.txt"), sync);
  if (build) {
    const marker = randomUUID();
    await writeFile(join(checkout, "image/revision"), marker + "\n");
    await expectTransition("Watch rebuild", {rebuild: ["provider"], restart: ["follower"]}, {timeoutMs: 120_000});
    assert.equal(await docker("exec", last.provider.id, "cat", "/restart-build-marker"), marker);
  }
  await stopWatch();
  await startWatch("provider");
  await expectTransition("watch --no-up provider attachment", {});
  await writeFile(join(checkout, "restart.txt"), randomUUID() + "\n");
  await expectTransition("named Watch restart", {restart: ["provider"]});
  // A new boot can be visible while Watch still holds the project lock to restart dependents.
  // Starting the already-running prerequisite gives a completion barrier without changing a guest.
  await waitFor(async () => {
    await compose("start", "foundation");
    return true;
  }, {label: "named Watch restart released its project lock", timeoutMs: 45_000});
  await expectTransition("named Watch completed with other guests unchanged", {});
} catch (error) {
  if (watch) console.error("DockAir Watch output:\n" + watch.log.text());
  throw error;
} finally {
  try {
    await stopWatch();
  } finally {
    try {
      await compose("down", "--volumes");
    } finally {
      if (build && (await findBuildImages()).length > 0) {
        const [record] = JSON.parse(await docker("image", "inspect", image));
        assert.equal(record.Config.Labels[ownerLabel], owner, "fixture tag owner changed");
        await docker("image", "rm", image);
        assert.deepEqual(await findBuildImages(), []);
        console.log("Removed owner-verified private build output " + image);
      }
    }
  }
}
assert.equal(await docker("ps", "-aq", "--filter", "label=com.dockair.compose.project=" + project), "");
console.log("compose-restart-propagation-ok");

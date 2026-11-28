import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { writeFile } from "node:fs/promises";
import { isAbsolute, join } from "node:path";
import { promisify } from "node:util";
import { assertDockairStatus, uniqueProject, validateVerifyRoot } from "../compose-watch/verify-lib.mjs";

const fixture = validateVerifyRoot(process.env, "compose-capabilities");
await assertDockairStatus(fixture);
const [client, binary] = process.argv.slice(2);
assert.ok((client === "docker" && !binary) || (client === "dockair" && isAbsolute(binary)));
const project = uniqueProject("dockair-caps");
const file = join(fixture.root, "compose.yaml");
const execute = promisify(execFile);
async function run(program, args) {
  return (await execute(program, args, { cwd: fixture.root, timeout: 90_000, maxBuffer: 512 * 1024 })).stdout.trim();
}
const docker = (...args) => run("docker", args);
const compose = (...args) => run(binary ?? "docker", [
  "compose", ...(binary ? ["--socket", fixture.socket] : []), "-p", project, "-f", file, ...args,
]);

const checkoutDrops = ["CAP_NET_RAW", "CAP_NET_BIND_SERVICE"];
const expectedDrops = ["CAP_NET_BIND_SERVICE", "CAP_NET_RAW"];
const additions = ["ipc_lock", "CAP_CHOWN", "net_bind_service", "CAP_IPC_LOCK"];
const expectedAdditions = ["CAP_CHOWN", "CAP_IPC_LOCK", "CAP_NET_BIND_SERVICE"];
async function writeProject(add, drop) {
  const lines = [
    "services:", "  control: &base", "    image: alpine:3.22", "    pull_policy: never", "    network_mode: none",
    "    command: [sleep, '3600']", "  worker:", "    <<: *base",
  ];
  if (drop.length) lines.push("    cap_drop: " + JSON.stringify(drop));
  if (add.length) lines.push("    cap_add: " + JSON.stringify(add));
  await writeFile(file, lines.join("\n") + "\n");
}
async function inspect(name) {
  const [found] = JSON.parse(await docker("inspect", project + "-" + name + "-1"));
  const prefix = client === "docker" ? "com.docker" : "com.dockair";
  assert.equal(found.Config.Labels[prefix + ".compose.project"], project);
  assert.equal(found.Config.Labels[prefix + ".compose.service"], name);
  assert.equal(found.State.Running, true);
  return found;
}
async function masks(id) {
  // Read the workload's process, independently of the /docker/exec process.
  const status = await docker("exec", id, "cat", "/proc/1/status");
  assert.match(status, /^Name:\s+sleep$/m);
  assert.match(status, /^Uid:\s+0\s+0\s+0\s+0$/m);
  const masks = {};
  for (const field of ["CapEff", "CapPrm", "CapBnd"]) {
    const match = status.match(new RegExp("^" + field + ":\\s+([a-f0-9]+)$", "mi"));
    assert.ok(match, "missing " + field + " for PID 1");
    masks[field] = match[1];
  }
  return masks;
}

const chown = 1n, bindService = 1n << 10n, netRaw = 1n << 13n, ipcLock = 1n << 14n;
const removedBits = bindService | netRaw;
assert.equal(await docker("ps", "-aq"), "");
await writeProject([], checkoutDrops);
try {
  await compose("up", "-d", "--wait");
  const control = await inspect("control"), worker = await inspect("worker");
  const baseline = await masks(control.Id), reduced = await masks(worker.Id);
  assert.deepEqual(control.HostConfig.CapDrop ?? [], []);
  assert.deepEqual(worker.HostConfig.CapDrop, expectedDrops);
  assert.deepEqual(worker.HostConfig.CapAdd ?? [], []);
  for (const field of Object.keys(baseline)) {
    const ordinary = BigInt("0x" + baseline[field]);
    assert.equal(ordinary & removedBits, removedBits, "default should include both dropped bits in " + field);
    assert.equal(ordinary & ipcLock, 0n, "default should omit IPC_LOCK in " + field);
    assert.equal(BigInt("0x" + reduced[field]), ordinary & ~removedBits, field);
  }
  // Both Compose clients discard an exact duplicate during YAML normalization.
  await writeProject([], [...checkoutDrops, checkoutDrops[0]]);
  await compose("up", "-d", "--wait");
  assert.equal((await inspect("worker")).Id, worker.Id);
  assert.equal((await inspect("control")).Id, control.Id);

  // Compose 5.8 hashes the declared order before its Moby client canonicalizes the
  // create request. DockAir hashes the canonical request it will send to the Engine.
  await writeProject([], [...checkoutDrops].reverse());
  await compose("up", "-d", "--wait");
  const reordered = await inspect("worker");
  if (client === "docker") assert.notEqual(reordered.Id, worker.Id);
  else assert.equal(reordered.Id, worker.Id);
  assert.deepEqual(reordered.HostConfig.CapDrop, expectedDrops);
  assert.deepEqual(await masks(reordered.Id), reduced);
  assert.equal((await inspect("control")).Id, control.Id);

  // Begin with an empty set, then add back just these named capabilities. This
  // includes one bit outside the stock default, plus bare and CAP_-prefixed names.
  await writeProject(additions, ["all", "ALL"]);
  await compose("up", "-d", "--wait");
  const updated = await inspect("worker");
  assert.notEqual(updated.Id, reordered.Id);
  assert.deepEqual(updated.HostConfig.CapDrop, ["ALL"]);
  assert.deepEqual(updated.HostConfig.CapAdd, expectedAdditions);
  const added = await masks(updated.Id);
  for (const [name, value] of Object.entries(added)) {
    assert.equal(BigInt("0x" + value), ipcLock | chown | bindService, name);
  }
  assert.equal((await inspect("control")).Id, control.Id);
  assert.deepEqual(await masks(control.Id), baseline);
  console.log(JSON.stringify({ client, project, baseline, reduced, added, control: control.Id, worker: worker.Id, reordered: reordered.Id, updated: updated.Id }));
} finally {
  try {
    await compose("down", "--volumes");
  } catch (error) {
    // The fixture can still tear down its own services when a broken client rejects cap_*.
    await writeProject([], []);
    await compose("down", "--volumes");
    throw error;
  }
  assert.equal(await docker("ps", "-aq"), "");
}
console.log("compose-capabilities-ok client=" + client);

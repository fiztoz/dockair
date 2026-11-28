import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { copyFile, cp, mkdir, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import {
  assertDockairStatus, requestGatewayRestart, spawnWatch, terminateWatch, validateVerifyRoot, waitFor,
} from "../compose-watch/verify-lib.mjs";

const fixture = validateVerifyRoot(process.env, "compose-replicas");
await assertDockairStatus(fixture);
const [binary, previousBinary] = process.argv.slice(2);
const project = "replicas-" + randomUUID().slice(0, 12);
const checkout = join(fixture.root, "checkout");
await mkdir(checkout);
const example = fileURLToPath(new URL(".", import.meta.url));
await copyFile(join(example, "compose.yaml"), join(checkout, "compose.yaml"));
await cp(join(example, "content"), join(checkout, "content"), { recursive: true });
const options = ["compose", "--socket", fixture.socket, "-p", project, "-f", join(checkout, "compose.yaml")];
const overlay = join(checkout, "replicas.yaml");
const configured = [...options, "-f", overlay];
const execute = promisify(execFile);
async function run(command, args) {
  return (await execute(command, args, { cwd: checkout, timeout: 120_000, maxBuffer: 512 * 1024 })).stdout.trim();
}
const docker = (...args) => run("docker", args);
const compose = (...args) => run(binary, [...options, ...args]);
const serviceExec = (index, ...cmd) => compose("exec", "-T", "--index", String(index), "web", ...cmd);
const scale = count => compose("up", "-d", "--wait", "--scale", "web=" + count);
const name = index => project + "-web-" + index;
const client = project + "-client-1";
const observedCacheVolumes = new Set();

async function inspect(target) {
  return JSON.parse(await docker("inspect", target))[0];
}
async function live(index) {
  const data = await inspect(name(index));
  assert.equal(data.Config.Labels["com.dockair.compose.project"], project);
  assert.equal(data.Config.Labels["com.dockair.compose.service"], "web");
  assert.equal(data.State.Health.Status, "healthy");
  const [binding] = data.NetworkSettings.Ports["8080/tcp"];
  assert.equal(binding.HostIp, "127.0.0.1");
  const cache = data.Mounts.find(mount => mount.Destination === "/cache").Name;
  observedCacheVolumes.add(cache);
  const boot = await docker("exec", data.Id, "cat", "/proc/sys/kernel/random/boot_id");
  const url = "http://127.0.0.1:" + binding.HostPort;
  assert.equal(await request(url + "/boot"), boot);
  return { id: data.Id, ip: data.NetworkSettings.Networks[project + "_default"].IPAddress, url, cache, boot };
}
async function request(url) {
  const result = await fetch(url, { signal: AbortSignal.timeout(4500) });
  assert.equal(result.status, 200);
  return (await result.text()).trim();
}
async function verifyDNS(replicas) {
  const query = [
    "import json, socket",
    "try: ips = {r[4][0] for r in socket.getaddrinfo('web', 8080, socket.AF_INET)}",
    "except socket.gaierror: ips = set()",
    "print(json.dumps(sorted(ips)))",
  ].join("\n");
  await waitFor(async () => {
    const answers = JSON.parse(await docker("exec", client, "python3", "-c", query));
    return JSON.stringify(answers) === JSON.stringify(replicas.map(r => r.ip).sort());
  }, { label: "service DNS matches the live replica IPs", timeoutMs: 25_000 });
}
async function verifyContent(replicas, text) {
  await waitFor(async () => {
    const responses = await Promise.all(replicas.map(r => request(r.url + "/content/message.txt")));
    return responses.every(value => value === text);
  }, { label: "Watch content on every replica", timeoutMs: 40_000 });
}
const writeOverlay = (replicas, revision) => writeFile(overlay,
  "services:\n  web:\n    deploy:\n      replicas: " + replicas + "\n    environment:\n      REVISION: " + revision + "\n");
const projectVolumes = () => docker("volume", "ls", "-q");

let watch;
async function stopWatch() {
  if (!watch) return;
  const result = await terminateWatch(watch.child, { signal: "SIGINT" });
  watch = undefined;
  assert.equal(result.escalated, false);
  assert.equal(result.code, 0);
}

try {
  await run(previousBinary ?? binary, [...options, "up", "-d", "--wait"]);
  const first = await live(1);
  if (previousBinary) assert.equal((await inspect(first.id)).Config.Labels["com.dockair.compose.replica"], undefined);
  const peer = (await inspect(client)).Id;
  await scale(2);
  const second = await live(2);
  assert.deepEqual(await live(1), first);
  assert.notEqual(first.url, second.url);
  assert.notEqual(first.boot, second.boot);
  assert.notEqual(first.cache, second.cache);
  for (const [index, replica] of [first, second].entries()) {
    assert.equal(await serviceExec(index + 1, "cat", "/proc/sys/kernel/random/boot_id"), replica.boot);
    await serviceExec(index + 1, "sh", "-ec", 'echo "$1" >/cache/index', "sh", String(index + 1));
  }
  await serviceExec(2, "sh", "-ec", 'echo "$1" >/shared/proof', "sh", project);
  assert.equal(await serviceExec(1, "cat", "/shared/proof"), project);
  await verifyDNS([first, second]);
  console.log("Singleton retained its ID, boot and published port. Both indexed guests served HTTP and shared DNS.");

  watch = spawnWatch([...options, "watch", "--no-up", "web"], { cwd: checkout, env: process.env, executable: binary });
  assert.ok(await watch.spawned);
  await waitFor(() => watch.log.text().includes("Watching " + project), { label: "Watch readiness", timeoutMs: 60_000 });
  await verifyContent([first, second], "first");
  await writeFile(join(checkout, "content/message.txt"), "second\n");
  await verifyContent([first, second], "second");
  await scale(3);
  const third = await live(3);
  await verifyContent([third], "second");
  await writeFile(join(checkout, "content/message.txt"), "third\n");
  await verifyContent([first, second, third], "third");
  await stopWatch();
  await verifyDNS([first, second, third]);
  console.log("Watch synced two existing replicas, initialized a third without a host edit, then updated all three.");

  // Apply a new revision with the declared replica count. The peer remains running.
  await writeOverlay(2, "revised");
  await run(binary, [...configured, "up", "-d", "--wait"]);
  const replaced = [await live(1), await live(2)];
  for (const [i, prior] of [first, second].entries()) {
    assert.notEqual(replaced[i].id, prior.id);
    assert.equal(replaced[i].cache, prior.cache);
    assert.equal(await serviceExec(i + 1, "cat", "/cache/index"), String(i + 1));
    assert.equal(await serviceExec(i + 1, "printenv", "REVISION"), "revised");
  }
  assert.equal((await inspect(client)).Id, peer);
  assert.equal(await docker("ps", "-aq", "--filter", "id=" + third.id), "");
  assert.equal(await docker("volume", "inspect", "--format", "{{.Name}}", third.cache), third.cache);
  await verifyDNS(replaced);
  await requestGatewayRestart(fixture);
  await compose("stop", "web");
  assert.equal((await inspect(name(2))).State.Running, false);
  assert.equal((await inspect(name(1))).State.Running, false);
  assert.equal((await inspect(client)).State.Running, true);
  await compose("start", "--wait", "web");
  for (const [i, replica] of replaced.entries()) assert.equal((await live(i + 1)).id, replica.id);
  await scale(0);
  assert.equal(await docker("ps", "-aq", "--filter", "label=com.dockair.compose.service=web"), "");
  await verifyDNS([]);
  assert.equal((await inspect(client)).Id, peer);
  await scale(1);
  const fresh = await live(1);
  assert.ok(![first, second, third].some(replica => replica.cache === fresh.cache));
  assert.equal(await serviceExec(1, "cat", "/shared/proof"), project);
  console.log("Declared replicas preserved separate cache volumes through recreation; stop, start and zero-scale passed.");
} finally {
  try {
    await stopWatch();
  } finally {
    await compose("down", "--volumes");
    // Docker-compatible scale-down can leave detached anonymous volumes. Remove only ones observed in this fixture.
    for (const volume of (await projectVolumes()).split(/\s+/).filter(Boolean)) {
      assert.ok(observedCacheVolumes.has(volume), "unexpected volume after down: " + volume);
      await docker("volume", "rm", volume);
    }
  }
}
console.log("replica lifecycle verified");

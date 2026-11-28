import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomBytes } from "node:crypto";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { isIPv4 } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";

// Uses only the Docker CLI and cached images. Supply a unique prefix from the native fixture
// so its fallback cleanup can identify the exact test tag even if the client is interrupted.
const name = process.argv[2] ?? "da-connect-" + randomBytes(8).toString("hex");
assert.match(name, /^da-connect-[0-9a-f]{12,16}$/);
const run = promisify(execFile);
const docker = async (...args) => (await run("docker", args, { timeout: 60_000, maxBuffer: 512 * 1024 })).stdout.trim();
const temp = await mkdtemp(join(tmpdir(), "dockair-network-file-"));
const body = Buffer.concat([Buffer.from("prestart\n"), randomBytes(48), Buffer.from([0, 255, 10])]);
const tag = name + ":probe";
const network = name + "-net";
const volume = name + "-vol";
const hostname = "before-connect";
const clean = [];
const errors = [];
const inspect = async () => JSON.parse(await docker("container", "inspect", name))[0];
async function checkCopy(file) {
  await docker("cp", name + ":/tmp/prestart-body", join(temp, file));
  assert.deepEqual(await readFile(join(temp, file)), body);
}

try {
  await docker("network", "create", network);
  clean.push(() => docker("network", "rm", network));
  assert.equal(await docker("volume", "create", volume), volume);
  clean.push(() => docker("volume", "rm", volume));
  await docker("image", "tag", "python:3.12-alpine", tag);
  clean.push(() => docker("image", "rm", "--no-prune", tag));
  const id = await docker("create", "--name", name, "--hostname", hostname, "--network", "bridge",
    "--publish", "127.0.0.1::8080", "--mount", "type=volume,src=" + volume + ",dst=/www",
    "--memory", "256m", "--cpus", "1", tag, "sh", "-ec",
    'test "$(hostname)" = before-connect; cp /tmp/prestart-body /www/index.html; exec python3 -m http.server 8080 --directory /www');
  clean.push(() => docker("rm", "-f", name));
  const before = await inspect();
  assert.equal(before.Id, id);
  assert.equal(before.State.Status, "created");
  assert.deepEqual(Object.keys(before.NetworkSettings.Networks), ["bridge"]);
  assert.equal(before.Mounts.find(mount => mount.Destination === "/www")?.Name, volume);
  await writeFile(join(temp, "payload"), body);
  await docker("cp", join(temp, "payload"), name + ":/tmp/prestart-body");
  await checkCopy("before");

  // The mutable input tag now points to plain Alpine. Recreating from that tag loses Python.
  await docker("image", "tag", "alpine:3.22", tag);
  const [retagged] = JSON.parse(await docker("image", "inspect", tag));
  assert.notEqual(retagged.Id, before.Image);
  await docker("network", "connect", "--alias", "after-copy", network, id);
  const attached = await inspect();
  assert.equal(attached.Id, id);
  assert.equal(attached.State.Status, "created");
  assert.equal(attached.Image, before.Image);
  assert.equal(attached.Config.Hostname, hostname);
  assert.deepEqual(attached.HostConfig.PortBindings, before.HostConfig.PortBindings);
  assert.deepEqual(attached.Mounts, before.Mounts);
  assert.deepEqual(Object.keys(attached.NetworkSettings.Networks).sort(), ["bridge", network].sort());
  assert.ok(attached.NetworkSettings.Networks[network].Aliases.includes("after-copy"));
  await checkCopy("after");

  await docker("start", id);
  const live = await inspect();
  assert.equal(live.Id, id);
  assert.equal(live.Image, before.Image);
  for (const key of ["bridge", network]) assert.ok(isIPv4(live.NetworkSettings.Networks[key].IPAddress));
  const [binding] = live.NetworkSettings.Ports["8080/tcp"];
  assert.equal(binding.HostIp, "127.0.0.1");
  const url = "http://127.0.0.1:" + binding.HostPort + "/";
  // Let the ordinary container's HTTP listener become ready after Docker start returns.
  await run("/usr/bin/curl", [
    "--noproxy", "*", "--silent", "--show-error", "--fail", "--retry-connrefused", "--retry", "8", "--retry-delay", "1",
    "--max-time", "3", "--output", join(temp, "response"), url,
  ], { timeout: 30_000 });
  assert.deepEqual(await readFile(join(temp, "response")), body);
  assert.equal(await docker("exec", id, "hostname"), hostname);
  if (process.argv.includes("--dockair")) {
    await assert.rejects(docker("network", "disconnect", network, id),
      error => error.code !== 0 && /disconnect/i.test(error.stderr));
    assert.equal((await inspect()).Id, id);
    assert.ok((await inspect()).NetworkSettings.Networks[network]);
  }
  console.log("testcontainers-prestart-connect-ok: " + body.length + " copied bytes, " + id + ", original image " +
    before.Image + ", named volume " + volume + " and HTTP " + url);
} catch (error) {
  errors.push(error);
} finally {
  for (const undo of clean.reverse()) {
    try { await undo(); } catch (error) { errors.push(error); }
  }
  await rm(temp, { recursive: true, force: true });
}
if (errors.length) throw new AggregateError(errors, "prestart network connect verification failed");

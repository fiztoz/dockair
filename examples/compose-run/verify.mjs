import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdir, writeFile } from "node:fs/promises";
import { isAbsolute, join } from "node:path";
import { promisify } from "node:util";
import { assertDockairStatus, validateVerifyRoot, waitFor } from "../compose-watch/verify-lib.mjs";

const fixture = validateVerifyRoot(process.env, "compose-run");
await assertDockairStatus(fixture);
const [client, binary] = process.argv.slice(2);
assert.ok((client === "docker" && !binary) || (client === "dockair" && isAbsolute(binary)));
const project = "run-" + randomUUID().slice(0, 8);
const checkout = join(fixture.root, "oneoff");
await mkdir(checkout);
const file = join(checkout, "compose.json");
const primaryName = project + "-api";
const retainedName = project + "-maintenance";
const failedName = project + "-failed";
const token = randomUUID();
const payload = "migration input " + randomUUID();
const revision = "v1-" + randomUUID();
const bootPath = "/proc/sys/kernel/random/boot_id";
const bootPattern = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/;
const execute = promisify(execFile);
function command(bin, args, input = "") {
  const result = execute(bin, args, { cwd: checkout, timeout: 90_000, maxBuffer: 1024 * 1024 });
  result.child.stdin.on("error", error => { if (error.code !== "EPIPE") result.child.kill(); });
  result.child.stdin.end(input);
  return result;
}
const docker = async (...args) => (await command("docker", args)).stdout.trim();
const compose = (args, input) => command(binary ?? "docker",
  ["compose", ...(client === "dockair" ? ["--socket", fixture.socket] : []), "-p", project, "-f", file, ...args], input);
const inspect = async name => JSON.parse(await docker("inspect", name))[0];
const stored = "/state/migration.sqlite";
const service = { cpus: 1, mem_limit: "256m", pull_policy: "never" };
const workerAlias = "worker-api";
const keepAlive = "setInterval(() => {}, 10000)";
const nodeCommand = ["node", "-e", keepAlive];
const model = { services: {
  argv: { image: "node:22-alpine", pull_policy: "never", entrypoint: [], command: nodeCommand, network_mode: "none",
    deploy: { resources: { limits: { cpus: "1", memory: "256m" } } } },
  seed: { ...service, image: "python:3.12-alpine",
    command: ["sh", "-ec", "mkdir -p /tmp/seed-http; echo " + token + " >/tmp/seed-http/seed; exec python -m http.server 8081 --bind 0.0.0.0 --directory /tmp/seed-http"],
    healthcheck: { test: ["CMD", "python", "-c",
      "import urllib.request; assert urllib.request.urlopen('http://127.0.0.1:8081/seed', timeout=1).read().strip() == b'" + token + "'"],
      interval: "1s", timeout: "2s", retries: 30 } },
  worker: { ...service, image: "python:3.12-alpine", container_name: primaryName,
    entrypoint: ["/usr/bin/env", "ENTRY_ORIGIN=service"],
    depends_on: { seed: { condition: "service_healthy" } },
    networks: { default: { aliases: [workerAlias] } },
    environment: { MIGRATION: "primary", BASE_SETTING: "from-service" }, volumes: ["out:/state"],
    ports: ["127.0.0.1::8080"],
    command: ["python", "-m", "http.server", "8080", "--bind", "0.0.0.0", "--directory", "/state"] },
}, volumes: { out: { driver_opts: { type: "directory" } } } };
await writeFile(file, JSON.stringify(model));

async function oneOffs() {
  const listing = await docker("ps", "-aq", "--no-trunc", "--filter", "label=com.docker.compose.project=" + project,
    "--filter", "label=com.docker.compose.oneoff=True");
  if (!listing) return [];
  const items = JSON.parse(await docker("inspect", ...listing.split(/\s+/)));
  for (const item of items) {
    assert.equal(item.Config.Labels["com.docker.compose.project"], project);
    assert.equal(item.Config.Labels["com.docker.compose.oneoff"], "True");
    assert.equal(item.Config.Labels["com.docker.compose.service"], "worker");
  }
  return items;
}
async function waitForOneOffs(expected) {
  await waitFor(async () => {
    const names = (await oneOffs()).map(item => item.Name.slice(1)).sort();
    return JSON.stringify(names) === JSON.stringify([...expected].sort());
  }, { label: "only the expected one-offs remain", timeoutMs: 20_000 });
}
const migration = `
import json, os, sqlite3, sys, urllib.request
seed = urllib.request.urlopen("http://seed:8081/seed", timeout=8).read().decode().strip()
assert seed == os.environ["SEED"]
assert os.environ["BASE_SETTING"] == "from-service"
assert os.environ["ENTRY_ORIGIN"] == "service"
row = [os.environ["MIGRATION"], sys.stdin.read().removesuffix("\\n"), seed]
with sqlite3.connect("${stored}") as db:
    db.execute("create table migrations (revision text primary key, payload text, seed text)")
    db.execute("insert into migrations values (?, ?, ?)", row)
print(json.dumps(row), flush=True)
print("migration committed", file=sys.stderr, flush=True)
`;
const query = "import json, sqlite3; print(json.dumps(sqlite3.connect('" + stored +
  "').execute('select revision, payload, seed from migrations').fetchone()))";

let retainedID;
async function check() {
  assert.equal(await docker("ps", "-aq"), "");
  if (client === "docker") {
    const version = await docker("compose", "version", "--short");
    assert.match(version, /^v?5\.8\.0(?:$|[-+])/);
    console.log("reference compose version", version);
  }
  const detached = await compose(["run", "--no-deps", "--name", retainedName, "-d", "worker", "sleep", "600"]);
  const retained = await inspect(retainedName);
  retainedID = retained.Id;
  assert.equal(detached.stdout.trim(), retainedID);
  assert.equal(retained.State.Running, true);
  assert.equal(retained.Config.Labels["com.docker.compose.oneoff"], "True");
  assert.deepEqual((await oneOffs()).map(c => c.Id), [retainedID]);
  assert.equal(await docker("ps", "-aq", "--no-trunc"), retainedID, "--no-deps created a canonical service or its dependency");
  assert.deepEqual(retained.HostConfig.PortBindings ?? {}, {});
  assert.ok(Object.values(retained.NetworkSettings.Ports ?? {}).every(bindings => !bindings?.length));
  const networks = Object.values(retained.NetworkSettings.Networks);
  assert.equal(networks.length, 1);
  for (const name of ["worker", workerAlias, primaryName]) assert.ok(!(networks[0].Aliases ?? []).includes(name));
  console.log("detached maintenance one-off has no primary, dependency, service aliases or published ports", retainedID);

  const ran = await compose(["run", "--rm", "-T", "-e", "MIGRATION=" + revision, "-e", "SEED=" + token,
    "worker", "python", "-c", migration], payload + "\n");
  assert.deepEqual(JSON.parse(ran.stdout.trim()), [revision, payload, token]);
  assert.match(ran.stderr, /^migration committed$/m);
  await waitForOneOffs([retainedName]);
  const seed = await inspect(project + "-seed-1");
  assert.equal(seed.State.Health.Status, "healthy");
  assert.deepEqual((await docker("ps", "-aq", "--no-trunc")).split(/\s+/).sort(), [seed.Id, retainedID].sort());
  console.log("foreground migration committed stdin and environment to SQLite through the healthy seed dependency", seed.Id);

  await compose(["up", "-d", "--wait", "worker"]);
  const primary = await inspect(primaryName);
  assert.equal(primary.State.Running, true);
  const boot = await docker("exec", primary.Id, "cat", bootPath);
  assert.match(boot, bootPattern);
  const [binding] = primary.NetworkSettings.Ports["8080/tcp"];
  assert.equal(binding.HostIp, "127.0.0.1");
  async function servesDatabase(port) {
    const response = await fetch("http://127.0.0.1:" + port + "/migration.sqlite", {signal: AbortSignal.timeout(3000)});
    return response.ok && Buffer.from(await response.arrayBuffer()).subarray(0, 16).toString() === "SQLite format 3\0";
  }
  await waitFor(() => servesDatabase(binding.HostPort), {label: "primary serves committed database", timeoutMs: 20_000});
  assert.equal(await docker("exec", primary.Id, "printenv", "MIGRATION"), "primary");
  assert.deepEqual(JSON.parse(await docker("exec", primary.Id, "python", "-c", query)), [revision, payload, token]);
  assert.equal((await inspect(retainedID)).State.Running, true);

  const publishedName = project + "-preview";
  const preview = await compose(["run", "-d", "--rm", "--no-deps", "--service-ports", "--use-aliases",
    "--name", publishedName, "worker"]);
  const published = await inspect(publishedName);
  assert.equal(preview.stdout.trim(), published.Id);
  assert.notEqual(published.Id, primary.Id);
  const [previewPort] = published.NetworkSettings.Ports["8080/tcp"];
  assert.equal(previewPort.HostIp, "127.0.0.1");
  assert.notEqual(previewPort.HostPort, binding.HostPort);
  const [endpoint] = Object.values(published.NetworkSettings.Networks);
  for (const name of [publishedName, "worker", workerAlias]) assert.ok(endpoint.Aliases.includes(name), name);
  await waitFor(() => servesDatabase(previewPort.HostPort), {label: "one-off serves database on its own port", timeoutMs: 20_000});
  await docker("stop", "-t", "1", published.Id);
  await waitForOneOffs([retainedName]);
  console.log("one-off inherited the service command and served the shared database on a second loopback port", previewPort.HostPort);

  // An explicit entrypoint can be a whole maintenance command. With no arguments after the
  // service name, the server's configured command must disappear from the actual guest argv.
  const argvProbe = `import json,os,sys; print(json.dumps([os.getenv("ENTRY_ORIGIN"),sys.argv[1:]]))`;
  const override = await compose(["run", "--rm", "--no-deps", "-T", "--entrypoint",
    `python -c '${argvProbe}' 'argument with spaces' ''`, "worker"]);
  assert.deepEqual(JSON.parse(override.stdout.trim()), [null, ["argument with spaces", ""]]);

  // Clearing the wrapper lets the positional command start directly, with its own argv intact.
  const cleared = await compose(["run", "--rm", "--no-deps", "-T", "--entrypoint=", "worker",
    "python", "-c", argvProbe, "literal $HOME", "--help"]);
  assert.deepEqual(JSON.parse(cleared.stdout.trim()), [null, ["literal $HOME", "--help"]]);
  await waitForOneOffs([retainedName]);
  console.log("entrypoint inherited, replaced with quoted argv, and cleared for a direct command");

  // '--', '-p', the empty argument and '--help' belong to the workload after its service name.
  const failed = "import json,sys; print(json.dumps(sys.argv[1:]), flush=True); print('one-off failure', file=sys.stderr, flush=True); sys.exit(37)";
  await assert.rejects(compose(["run", "--rm", "--name", failedName, "-T", "worker", "python", "-c", failed,
    "--", "-p", "", "--help"]), error => {
    assert.equal(error.code, 37);
    assert.deepEqual(JSON.parse(error.stdout.trim()), ["--", "-p", "", "--help"]);
    assert.match(error.stderr, /^one-off failure$/m);
    return true;
  });
  await waitForOneOffs([retainedName]);
  const after = await inspect(primaryName);
  assert.equal(after.Id, primary.Id);
  assert.equal(await docker("exec", after.Id, "cat", bootPath), boot);
  assert.deepEqual(after.NetworkSettings.Ports["8080/tcp"], [binding]);
  assert.equal((await inspect(seed.Id)).State.Health.Status, "healthy");
  assert.equal(await servesDatabase(binding.HostPort), true);
  assert.deepEqual((await docker("ps", "-aq", "--no-trunc")).split(/\s+/).sort(), [seed.Id, primary.Id, retainedID].sort());
  console.log("foreground failure returned 37 and auto-removed its guest; original primary still serves SQL data",
    JSON.stringify({id: primary.Id, boot, port: binding.HostPort}));

  // Start with an image that actually supplies both defaults so each YAML reset is observable.
  const [image] = JSON.parse(await docker("image", "inspect", model.services.argv.image));
  assert.ok(image.Config.Entrypoint.length && image.Config.Cmd.length);
  const guestArgv = "JSON.stringify(require('fs').readFileSync('/proc/1/cmdline','utf8').split('\\0').slice(0,-1))";
  async function verifyGuestLimits(container, cpus, memoryMiB) {
    const bytes = memoryMiB * 2 ** 20;
    assert.deepEqual([container.HostConfig.NanoCpus, container.HostConfig.Memory], [cpus * 1e9, bytes]);
    // Apple's VM has extra capacity for guest services. The cgroup governs the actual application.
    const [quota, period, memory] = (await docker("exec", container.Id, "cat",
      "/sys/fs/cgroup/cpu.max", "/sys/fs/cgroup/memory.max")).split(/\s+/).map(Number);
    assert.ok(quota > 0 && period > 0);
    assert.deepEqual([quota / period, memory], [cpus, bytes]);
    return { quota, period, memory };
  }
  await compose(["up", "-d", "--wait", "argv"]);
  const first = await inspect(project + "-argv-1");
  assert.deepEqual(first.Config.Entrypoint ?? [], []);
  assert.deepEqual(first.Config.Cmd, nodeCommand);
  assert.deepEqual(JSON.parse(await docker("exec", first.Id, "node", "-p", guestArgv)), nodeCommand);
  const firstCapacity = await verifyGuestLimits(first, 1, 256);
  model.services.argv.entrypoint = nodeCommand;
  model.services.argv.command = [];
  model.services.argv.deploy.resources.limits = { cpus: "2", memory: "384m" };
  await writeFile(file, JSON.stringify(model));
  await compose(["up", "-d", "--wait", "argv"]);
  const second = await inspect(project + "-argv-1");
  assert.notEqual(second.Id, first.Id);
  assert.deepEqual(second.Config.Entrypoint, nodeCommand);
  assert.deepEqual(second.Config.Cmd ?? [], []);
  assert.deepEqual(JSON.parse(await docker("exec", second.Id, "node", "-p", guestArgv)), nodeCommand);
  const secondCapacity = await verifyGuestLimits(second, 2, 384);
  await compose(["up", "-d", "--wait", "argv"]);
  assert.equal((await inspect(project + "-argv-1")).Id, second.Id);
  assert.equal((await inspect(primaryName)).Id, primary.Id);
  console.log("Compose entrypoint: [] and command: [] survived normalization, create, exec and reconciliation");
  console.log("deploy.resources.limits changed the running guest capacity", JSON.stringify([firstCapacity, secondCapacity]));
}

try { await check(); }
catch (error) {
  const seed = await inspect(project + "-seed-1").catch(() => null);
  const labels = seed?.Config?.Labels ?? {};
  if (["com.dockair.compose", "com.docker.compose"].some(prefix =>
    labels[prefix + ".project"] === project && labels[prefix + ".service"] === "seed")) {
    const logs = await command("docker", ["logs", "--tail", "8", seed.Id]).catch(() => null);
    console.error("seed at failure", JSON.stringify({id: seed.Id, status: seed.State.Status, exit: seed.State.ExitCode,
      health: seed.State.Health?.Status, lastProbe: seed.State.Health?.Log?.at(-1)?.Output?.slice(-1000),
      logs: logs && (logs.stdout + logs.stderr).slice(-2000)}));
  }
  throw error;
}
finally {
  // Ordinary Compose down excludes one-offs. Remove only this fixture's project/service-labelled one-offs by ID.
  for (const item of await oneOffs()) await docker("rm", "-fv", item.Id);
  await compose(["down", "--volumes"]);
  assert.equal(await docker("ps", "-aq"), "");
  assert.equal(await docker("volume", "ls", "-q"), "");
}
console.log("compose-run-ok client=" + client);

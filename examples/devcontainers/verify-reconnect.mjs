// Exercise the real Docker CLI across an owned gateway outage; no GUI claims.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { readFile, writeFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import { promisify } from "node:util";
import { fileURLToPath } from "node:url";

const execute = promisify(execFile);
const manifest = process.argv[2];
assert.ok(manifest && process.argv.slice(3).every(value => value === "--during-save"),
  "usage: node verify-reconnect.mjs /private/tmp/dockair-ide-SESSION/session.json [--during-save]");
const session = JSON.parse(await readFile(manifest, "utf8"));
assert.ok(session.directory.startsWith("/private/tmp/dockair-ide-"));
assert.equal(manifest, join(session.directory, "session.json"));
for (const [key, value] of Object.entries({ socket: "docker.sock", dataDir: "state", dockerConfig: "docker-config", workspace: "dockair-workspace" })) {
  assert.equal(session[key], join(session.directory, value));
}
const example = dirname(fileURLToPath(import.meta.url));
const dockair = join(example, "../../bin/dockair");
const wrapper = join(example, "../../scripts/docker-reconnect.mjs");
const environment = Object.fromEntries(Object.entries(process.env).filter(([key]) =>
  !key.startsWith("DOCKER_") && !key.startsWith("BUILDX_") && key !== "BUILDKIT_HOST"));
if (session.initImage) environment.DOCKAIR_INIT_IMAGE = session.initImage;
const env = { ...environment, DOCKER_HOST: "unix://" + session.socket, DOCKER_CONFIG: session.dockerConfig };
const options = { env, timeout: 35_000, maxBuffer: 4 * 1024 * 1024 };
const docker = (await execute("/usr/bin/which", ["docker"], options)).stdout.trim();
env.DOCKAIR_DOCKER_BIN = docker;
const args = ["inspect", "--type", "container", session.containerID];
const inspection = async () => JSON.parse((await execute(docker, args, options)).stdout)[0];
const owned = details => {
  assert.equal(details.Config.Labels["devcontainer.local_folder"], session.workspace);
  assert.equal(details.State.Running, true);
  assert.equal(details.State.StartedAt, session.nativeStartedAt, "gateway restart must preserve the native run");
};
owned(await inspection());
const scheduled = {};
if (process.argv.includes("--during-save")) {
  const entries = (await readFile(join(session.directory, "api-probe.jsonl"), "utf8")).trim().split("\n").map(JSON.parse);
  const activation = entries.findLast(entry => entry.event === "activation" && entry.scheme === "vscode-remote");
  assert.ok(activation && Date.now() - Date.parse(activation.at) >= 120_000, "wait for the probe's one-minute cadence");
  const run = entries.filter(entry => entry.run === activation.run);
  assert.ok(!run.some(entry => ["completed", "failed"].includes(entry.event)), "the API probe must still be active");
  const previous = run.findLast(entry => entry.event === "document-round-ok");
  assert.ok(previous, "wait for a successful document save first");
  const wait = Date.parse(previous.at) + 60_000 - 2000 - Date.now();
  assert.ok(wait > 0 && wait <= 60_000, "the next save schedule is stale; do not count an already-stalled probe as a timed outage");
  scheduled.apiRun = activation.run;
  scheduled.saveRound = previous.round + 1;
  console.log("Scheduling owned gateway outage across the next API document save (" + wait + " ms).");
  await new Promise(resolve => setTimeout(resolve, wait));
}
const gateway = action => execute(dockair,
  [action, "--data-dir", session.dataDir, "--socket", session.socket], { ...options, env: environment });
const result = { startedAt: new Date().toISOString(), ...scheduled };
let stopped = false;
let pending;
let pendingExec;
const proofPath = "/tmp/dockair-reconnect-" + session.containerID;
try {
  await gateway("stop");
  stopped = true;
  const before = performance.now();
  await assert.rejects(execute(docker, args, options), error => {
    assert.equal(error.code, 1);
    assert.match(error.stderr, /dial unix .*: connect: no such file or directory/);
    result.rawFailureMs = performance.now() - before;
    return true;
  });
  let settled = false;
  const started = performance.now();
  result.inspectionStartedAt = new Date().toISOString();
  pending = execute(process.execPath, [wrapper, ...args], options).then(value => ({ value }), error => ({ error }))
    .finally(() => { settled = true; });
  let execSettled = false;
  pendingExec = execute(process.execPath, [wrapper, "exec", session.containerID, "sh", "-c", "printf 'once\\n' >> " + proofPath], options)
    .then(value => ({ value }), error => ({ error })).finally(() => { execSettled = true; });
  await new Promise(resolve => setTimeout(resolve, 8000));
  assert.equal(settled, false, "inspection must wait through the deliberate eight-second outage");
  assert.equal(execSettled, false, "exec must wait without launching during the outage");
  result.gatewayStartRequestedAt = new Date().toISOString();
  await gateway("start");
  stopped = false;
  result.gatewayReadyAt = new Date().toISOString();
  const completed = await pending;
  if (completed.error) throw completed.error;
  assert.equal(completed.value.stderr, "");
  const details = JSON.parse(completed.value.stdout);
  assert.equal(details.length, 1, "failed-attempt JSON must not contaminate the response");
  owned(details[0]);
  result.recoveredInspectionMs = performance.now() - started;
  const executed = await pendingExec;
  if (executed.error) throw executed.error;
  const proof = await execute(docker, ["exec", session.containerID, "cat", proofPath], options);
  assert.equal(proof.stdout, "once\n", "exec must run exactly once");
  await execute(docker, ["exec", session.containerID, "rm", proofPath], options);
  result.execOnce = true;
  const missing = performance.now();
  await assert.rejects(execute(process.execPath, [wrapper, "inspect", "--type", "container", "dockair-reconnect-missing-" + session.containerID], options), error => {
    assert.equal(error.code, 1);
    assert.match(error.stderr, /not found|No such/i);
    result.missingContainerMs = performance.now() - missing;
    assert.ok(result.missingContainerMs < 5000, "a genuine missing container must fail immediately");
    return true;
  });
  owned(await inspection());
  result.completedAt = new Date().toISOString();
  // Keep API evidence separate from manual editor-ready checkpoint flags.
  const latest = JSON.parse(await readFile(manifest, "utf8"));
  latest.reconnectChecks ??= [];
  latest.reconnectChecks.push(result);
  await writeFile(manifest, JSON.stringify(latest, null, 2) + "\n");
  console.log(JSON.stringify(result, null, 2));
  console.log("devcontainers-inspect-reconnect-ok: real socket outage, inspection recovery, exec once, genuine missing-container error and unchanged guest");
} finally {
  if (stopped) await gateway("start");
  if (pending) await pending;
  if (pendingExec) await pendingExec;
}

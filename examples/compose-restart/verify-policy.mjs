import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { writeFile } from "node:fs/promises";
import { isAbsolute, join } from "node:path";
import { promisify } from "node:util";
import { assertDockairStatus, validateVerifyRoot, waitFor } from "../compose-watch/verify-lib.mjs";

const fixture = validateVerifyRoot(process.env, "compose-restart-policy");
await assertDockairStatus(fixture);
const [binary] = process.argv.slice(2);
assert.ok(isAbsolute(binary));
const execute = promisify(execFile);
const project = "retry-" + randomUUID().slice(0, 12);
const file = join(fixture.root, "compose.json");
const name = project + "-failing-1";
const label = "com.dockair.compose.project";
const docker = async (...args) => (await execute("docker", args, {timeout: 70_000})).stdout;
const compose = (...args) => execute(binary, ["compose", "--socket", fixture.socket, "-f", file, "-p", project, ...args],
  {timeout: 45_000});
const inventory = async () => (await docker("ps", "-aq", "--no-trunc", "--filter", "label=" + label + "=" + project)).trim();
const inspect = async id => JSON.parse(await docker("inspect", id))[0];

// TestAttachRestart in docker/compose v5.8.0 runs this command with two retries.
// Pin the locally cached Alpine and run without networking. A conflicting service policy exercises precedence.
await writeFile(file, JSON.stringify({services: {failing: {
  image: "alpine:3.22", network_mode: "none", pull_policy: "never", cpus: 1, mem_limit: "256m",
  command: 'sh -c "sleep 0.1 && echo world && /bin/false"',
  restart: "always", deploy: {restart_policy: {condition: "on-failure", max_attempts: 2}},
}}}));
assert.equal(await inventory(), "");
try {
  await compose("up", "-d");
  const id = await inventory();
  assert.match(id, /^[a-f0-9]{64}$/);
  const initial = await inspect(id);
  assert.equal(initial.Name, "/" + name);
  assert.equal(initial.Config.Labels[label], project);
  assert.equal(initial.Config.Labels["com.dockair.compose.service"], "failing");
  assert.deepEqual(initial.HostConfig.RestartPolicy, {Name: "on-failure", MaximumRetryCount: 2});
  assert.equal((await docker("wait", id)).trim(), "1");
  // The wait API releases only once the retry budget has been exhausted; a collector can still be draining.
  const final = await inspect(id);
  assert.equal(final.Id, id);
  assert.equal(final.RestartCount, 2);
  assert.equal(final.State.Status, "exited");
  assert.equal(final.State.ExitCode, 1);
  await waitFor(async () => (await docker("logs", id)) === "world\nworld\nworld\n",
    {label: "one world line from each of the three guest executions", timeoutMs: 15_000});
  console.log("compose-restart-policy-ok", JSON.stringify({id, retries: final.RestartCount, exits: 3, code: final.State.ExitCode}));
} finally {
  await compose("down", "--volumes");
  assert.equal(await inventory(), "");
}

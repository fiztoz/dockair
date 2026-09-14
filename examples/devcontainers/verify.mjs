import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { readFile, writeFile } from "node:fs/promises";
import { promisify } from "node:util";
import { fileURLToPath } from "node:url";

const execute = promisify(execFile);
const workspace = process.argv[2];
assert.ok(workspace?.includes("dockair-"));
assert.ok(process.env.DOCKER_HOST?.startsWith("unix://"));
const cli = fileURLToPath(new URL("node_modules/@devcontainers/cli/devcontainer.js", import.meta.url));
const options = { timeout: 120_000, maxBuffer: 4 * 1024 * 1024 };
const docker = async args => (await execute("docker", args, options)).stdout;
const devcontainer = async args => (await execute(process.execPath, [cli, ...args], options)).stdout;
const info = JSON.parse(await docker(["info", "--format", "{{json .}}"]));
assert.equal(info.OperatingSystem, "DockAir on macOS");
const up = async () => {
  const result = JSON.parse(await devcontainer(["up", "--workspace-folder", workspace]));
  assert.equal(result.outcome, "success");
  assert.equal(result.remoteUser, "root");
  return result;
};
const exec = args => devcontainer(["exec", "--workspace-folder", workspace, ...args]);
let containerID;
try {
  await writeFile(workspace + "/host-proof", "host-to-guest-ok");
  const first = await up();
  containerID = first.containerId;
  assert.equal(await readFile(workspace + "/.created-proof", "utf8"), "created\n");
  assert.equal(await readFile(workspace + "/.started-proof", "utf8"), "started\n");
  assert.equal(await exec(["sh", "-c", "printf '%s|%s' \"$DOCKAIR_CONTAINER_PROOF\" \"$DOCKAIR_REMOTE_PROOF\""]),
    "container-env-ok|remote-env-ok");
  assert.equal(await exec(["cat", "host-proof"]), "host-to-guest-ok");
  await exec(["sh", "-c", "printf guest-to-host-ok > guest-proof"]);
  assert.equal(await readFile(workspace + "/guest-proof", "utf8"), "guest-to-host-ok");
  await writeFile(workspace + "/host-proof", "updated-host-ok");
  assert.equal(await exec(["cat", "host-proof"]), "updated-host-ok");
  await assert.rejects(exec(["sh", "-c", "printf exec-stderr >&2; exit 7"]), error =>
    error.code === 7 && error.stderr.includes("exec-stderr"));
  const reused = await up();
  assert.equal(reused.containerId, containerID);
  assert.equal(await readFile(workspace + "/.created-proof", "utf8"), "created\n");
  assert.equal(await readFile(workspace + "/.started-proof", "utf8"), "started\n");
  await docker(["stop", "--time", "1", containerID]);
  const restarted = await up();
  assert.equal(restarted.containerId, containerID);
  assert.equal(await readFile(workspace + "/.created-proof", "utf8"), "created\n");
  assert.equal(await readFile(workspace + "/.started-proof", "utf8"), "started\nstarted\n");
  assert.equal(await exec(["cat", "guest-proof"]), "guest-to-host-ok");
} finally {
  if (containerID) await docker(["rm", "--force", "--volumes", containerID]);
}
console.log("devcontainers-native-ok: workspace sharing, lifecycle commands, environment, exec and restart");

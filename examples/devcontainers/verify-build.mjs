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
const options = { timeout: 180_000, maxBuffer: 8 * 1024 * 1024 };
const docker = async args => (await execute("docker", args, options)).stdout;
const devcontainer = async args => (await execute(process.execPath, [cli, ...args], options)).stdout;
const info = JSON.parse(await docker(["info", "--format", "{{json .}}"]));
assert.equal(info.OperatingSystem, "DockAir on macOS");
const up = async () => {
  const result = JSON.parse(await devcontainer([
    "up", "--workspace-folder", workspace, "--include-merged-configuration", "--log-level", "debug",
  ]));
  assert.equal(result.outcome, "success");
  assert.equal(result.remoteUser, "root");
  return result;
};
const exec = args => devcontainer(["exec", "--workspace-folder", workspace, ...args]);
const containers = new Set();
const images = new Set();
try {
  await writeFile(workspace + "/host-proof", "build-workspace-ok");
  const first = await up();
  containers.add(first.containerId);
  const [details] = JSON.parse(await docker(["inspect", first.containerId]));
  assert.ok(details.Config.Image.startsWith("vsc-dockair-workspace-"));
  images.add(details.Config.Image);
  assert.ok(details.Config.Env.includes("DOCKAIR_FEATURE_PROOF=feature-env-ok"));
  const metadata = JSON.parse(details.Config.Labels["devcontainer.metadata"]);
  assert.ok(metadata.some(entry => entry.id === "./features/proof" && entry.postCreateCommand));
  assert.equal(await exec(["dockair-proof"]), "feature-option-ok");
  assert.equal(await exec(["cat", "/usr/local/share/dockair-build-proof"]), "dockerfile-copy-ok\n");
  assert.equal(await exec(["cat", "/usr/local/share/dockair-arg-proof"]), "build-arg-ok");
  assert.equal(await exec(["sh", "-c", "printf '%s|%s|%s' \"$DOCKAIR_FEATURE_PROOF\" \"$DOCKAIR_CONTAINER_PROOF\" \"$DOCKAIR_REMOTE_PROOF\""]),
    "feature-env-ok|container-env-ok|remote-env-ok");
  assert.equal(await exec(["cat", "host-proof"]), "build-workspace-ok");
  assert.equal(await readFile(workspace + "/.created-proof", "utf8"), "created\n");
  assert.equal(await readFile(workspace + "/.feature-created-proof", "utf8"), "feature-created\n");
  assert.equal(await readFile(workspace + "/.attached-proof", "utf8"), "attached\n");
  assert.equal(await docker(["exec", "--user", "developer", first.containerId, "id", "-u"]), "1000\n");
  assert.equal(await docker(["exec", "--user", "developer", first.containerId, "dockair-proof"]), "feature-option-ok");
  const reused = await up();
  assert.equal(reused.containerId, first.containerId);
  assert.equal(await readFile(workspace + "/.feature-created-proof", "utf8"), "feature-created\n");
  await docker(["stop", "--time", "1", first.containerId]);
  assert.equal((await up()).containerId, first.containerId);
  assert.equal(await readFile(workspace + "/.started-proof", "utf8"), "started\nstarted\n");
  assert.equal(await exec(["dockair-proof"]), "feature-option-ok");
  assert.equal(await readFile(workspace + "/.attached-proof", "utf8"), "attached\nattached\nattached\n");
} finally {
  for (const id of containers) await docker(["rm", "--force", "--volumes", id]);
  for (const image of images) await docker(["image", "rm", image]);
}
console.log("devcontainers-build-ok: Dockerfile target/context/args, local Feature/options/metadata, lifecycle, non-root exec and restart");

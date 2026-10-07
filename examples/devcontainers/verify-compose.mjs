import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { copyFile, mkdir, readFile, writeFile } from "node:fs/promises";
import { createHash } from "node:crypto";
import { promisify } from "node:util";
import { fileURLToPath } from "node:url";

const execute = promisify(execFile);
const workspace = process.argv[2];
assert.ok(workspace?.includes("dockair-"));
assert.ok(process.env.DOCKER_HOST?.startsWith("unix://"));
const cli = fileURLToPath(new URL("node_modules/@devcontainers/cli/devcontainer.js", import.meta.url));
const source = new URL("../compose-development/", import.meta.url);
for (const file of ["compose.yaml", "Dockerfile", "app.py", "message.txt"]) {
  await copyFile(new URL(file, source), workspace + "/" + file);
}
const project = "dockair-devcontainer-" + createHash("sha256").update(workspace).digest("hex").slice(0, 10);
await writeFile(workspace + "/compose.yaml", "name: " + project + "\n" + await readFile(workspace + "/compose.yaml", "utf8"));
// Compose 5.6 Bake grants reads within the context. Keep CLI-generated Dockerfiles there.
const generated = workspace + "/.devcontainer/generated";
await mkdir(generated, { recursive: true });
const options = {
  timeout: 180_000, maxBuffer: 8 * 1024 * 1024,
  env: { ...process.env, TMPDIR: generated },
};
const docker = async args => (await execute("docker", args, options)).stdout;
const devcontainer = async args => (await execute(process.execPath, [cli, ...args], options)).stdout;
const up = async () => {
  const result = JSON.parse(await devcontainer(["up", "--workspace-folder", workspace, "--log-level", "debug"]));
  assert.equal(result.outcome, "success");
  assert.equal(result.remoteWorkspaceFolder, "/app");
  assert.equal(result.remoteUser, "root");
  return result;
};
const exec = args => devcontainer(["exec", "--workspace-folder", workspace, ...args]);
const images = new Set();
try {
  const first = await up();
  const [details] = JSON.parse(await docker(["inspect", first.containerId]));
  assert.equal(details.Config.Labels["devcontainer.local_folder"], workspace);
  assert.equal(details.Config.Labels["com.docker.compose.project"], project);
  images.add(details.Config.Image);
  assert.equal(await exec(["sh", "-c", "printf '%s|%s' \"$PWD\" \"$DOCKAIR_COMPOSE_REMOTE\""]), "/app|compose-remote-ok");
  assert.equal(await readFile(workspace + "/.compose-created-proof", "utf8"), "created\n");
  assert.equal(await readFile(workspace + "/.compose-started-proof", "utf8"), "started\n");
  assert.equal(await exec(["python3", "-c", "import json,urllib.request; print(json.load(urllib.request.urlopen('http://127.0.0.1:8080/'))['message'], end='')"]), "development-ready");
  await exec(["sh", "-c", "printf 'compose-workspace-ok' > guest-proof"]);
  assert.equal(await readFile(workspace + "/guest-proof", "utf8"), "compose-workspace-ok");
  assert.equal((await up()).containerId, first.containerId);
  await docker(["stop", "--time", "1", first.containerId]);
  assert.equal((await up()).containerId, first.containerId);
  assert.equal(await readFile(workspace + "/.compose-started-proof", "utf8"), "started\nstarted\n");
  assert.equal(await exec(["sh", "-c", "printf '%s' \"$DOCKAIR_COMPOSE_REMOTE\""]), "compose-remote-ok");
} catch (error) {
  try { console.error(await docker(["compose", "-p", project, "-f", workspace + "/compose.yaml", "logs", "--no-color"])); } catch {}
  throw error;
} finally {
  await docker(["compose", "-p", project, "-f", workspace + "/compose.yaml", "down", "--timeout", "1", "--volumes", "--rmi", "local"]);
  for (const image of images) {
    if (!image.includes(project)) await docker(["image", "rm", image]);
  }
}
console.log("devcontainers-compose-ok: built application, database DNS, lifecycle, environment, workspace write, reuse and restart");

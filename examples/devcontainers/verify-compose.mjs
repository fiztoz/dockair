import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { copyFile, mkdir, readFile, readdir, realpath, rmdir, unlink, writeFile } from "node:fs/promises";
import { createHash } from "node:crypto";
import { tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";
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
const hostTemp = await realpath(tmpdir());
const checkout = await realpath(workspace);
assert.ok(hostTemp !== checkout && !hostTemp.startsWith(checkout + "/"));
const userData = join(dirname(workspace), "devcontainer-user-data");
await mkdir(userData);
const generated = new Set();
async function collectGeneratedDockerfiles() {
  const overrides = join(userData, "docker-compose");
  const entries = await readdir(overrides).catch(error => {
    if (error.code === "ENOENT") return [];
    throw error;
  });
  for (const name of entries.filter(name => name.startsWith("docker-compose.devcontainer.build-"))) {
    const config = await readFile(join(overrides, name), "utf8");
    const match = /^\s*dockerfile:\s*(.+)$/m.exec(config);
    assert.ok(match, "missing generated Dockerfile in this run's build override");
    const file = await realpath(match[1].trim());
    assert.equal(basename(file), "Dockerfile-with-features");
    assert.equal(dirname(dirname(file)), join(hostTemp, "devcontainercli", "container-features"));
    assert.match(basename(dirname(file)), /^\d+\.\d+\.\d+-\d+$/);
    generated.add(file);
  }
}
const options = {
  timeout: 180_000, maxBuffer: 8 * 1024 * 1024,
};
const docker = async args => (await execute("docker", args, options)).stdout;
const devcontainer = async ([command, ...args]) =>
  (await execute(process.execPath, [cli, command, "--user-data-folder", userData, ...args], options)).stdout;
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
  await collectGeneratedDockerfiles();
  assert.ok(generated.size > 0, "the CLI did not build using its ordinary host-temp Dockerfile");
  const [details] = JSON.parse(await docker(["inspect", first.containerId]));
  assert.equal(details.Config.Labels["devcontainer.local_folder"], workspace);
  assert.equal(details.Config.Labels["com.docker.compose.project"], project);
  images.add(details.Config.Image);
  assert.equal(await exec(["sh", "-c", "printf '%s|%s' \"$PWD\" \"$DOCKAIR_COMPOSE_REMOTE\""]), "/app|compose-remote-ok");
  assert.equal(await readFile(workspace + "/.compose-created-proof", "utf8"), "created\n");
  assert.equal(await readFile(workspace + "/.compose-started-proof", "utf8"), "started\n");
  assert.equal(await exec(["python3", "-c", "import json,urllib.request; print(json.load(urllib.request.urlopen('http://127.0.0.1:8080/'))['message'], end='')"]), "development-ready");
  const [port] = details.NetworkSettings.Ports["8080/tcp"];
  assert.equal(port.HostIp, "127.0.0.1");
  const url = "http://127.0.0.1:" + port.HostPort;
  const firstResponse = await fetch(url, { signal: AbortSignal.timeout(5000) });
  assert.deepEqual(await firstResponse.json(), { message: "development-ready", visits: 0 });
  const write = await fetch(url + "/visits", { method: "POST", signal: AbortSignal.timeout(5000) });
  assert.deepEqual(await write.json(), { visits: 1 });
  const total = await docker(["compose", "-p", project, "-f", workspace + "/compose.yaml", "exec", "-T", "db",
    "psql", "-U", "dockair", "-d", "development", "-Atc", "SELECT total FROM visits WHERE id = 1"]);
  assert.equal(total.trim(), "1");
  await exec(["sh", "-c", "printf 'compose-workspace-ok' > guest-proof"]);
  assert.equal(await readFile(workspace + "/guest-proof", "utf8"), "compose-workspace-ok");
  assert.equal((await up()).containerId, first.containerId);
  await docker(["stop", "--time", "1", first.containerId]);
  assert.equal((await up()).containerId, first.containerId);
  assert.equal(await readFile(workspace + "/.compose-started-proof", "utf8"), "started\nstarted\n");
  assert.equal(await exec(["sh", "-c", "printf '%s' \"$DOCKAIR_COMPOSE_REMOTE\""]), "compose-remote-ok");
} catch (error) {
  console.error("Dev Containers application verification failed:", error.message);
  try { console.error(await docker(["compose", "-p", project, "-f", workspace + "/compose.yaml", "logs", "--no-color"])); } catch {}
  throw error;
} finally {
  try {
    try {
      await docker(["compose", "-p", project, "-f", workspace + "/compose.yaml", "down", "--timeout", "1", "--volumes", "--rmi", "local"]);
    } catch (error) {
      const remaining = await docker(["ps", "--all", "--no-trunc", "--filter", "label=com.docker.compose.project=" + project,
        "--format", "{{.ID}} {{.Names}} {{.State}}"]);
      const network = await docker(["network", "inspect", project + "_default", "--format", "{{json .Containers}}"])
        .catch(inspectError => inspectError.stderr || inspectError.message);
      console.error("Compose teardown containers:", remaining.trim(), "network endpoints:", network.trim());
      throw error;
    }
    for (const image of images) {
      if (!image.includes(project)) await docker(["image", "rm", image]);
    }
  } finally {
    await collectGeneratedDockerfiles();
    for (const file of generated) {
      await unlink(file);
      await rmdir(dirname(file));
    }
  }
}
console.log("devcontainers-compose-ok: generated Dockerfile from", [...generated].join(", "),
  "served loopback HTTP, committed SQL, lifecycle, environment, workspace write, reuse and restart");

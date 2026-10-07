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
const uidDockerfile = fileURLToPath(new URL("node_modules/@devcontainers/cli/scripts/updateUID.Dockerfile", import.meta.url));
const options = { timeout: 180_000, maxBuffer: 8 * 1024 * 1024 };
const docker = async args => (await execute("docker", args, options)).stdout;
const devcontainer = async args => (await execute(process.execPath, [cli, ...args], options)).stdout;
assert.equal(JSON.parse(await docker(["info", "--format", "{{json .}}"])).OperatingSystem, "DockAir on macOS");
const containers = new Set();
const images = new Set();
try {
  const first = JSON.parse(await devcontainer(["up", "--workspace-folder", workspace]));
  assert.equal(first.outcome, "success");
  containers.add(first.containerId);
  const [details] = JSON.parse(await docker(["inspect", first.containerId]));
  const base = details.Config.Image;
  assert.ok(base.startsWith("vsc-dockair-workspace-"));
  images.add(base);
  await docker(["rm", "--force", "--volumes", first.containerId]);
  containers.delete(first.containerId);

  // Positive control: the exact pinned CLI UID Dockerfile can rewrite an image
  // that the builder can obtain from a public registry.
  const controlImage = base.replace(/:latest$/, "") + "-published-uid";
  images.add(controlImage);
  const publishedBase = "mcr.microsoft.com/devcontainers/base:alpine3.22";
  const identity = (await docker([
    "run", "--rm", "--memory=512m", "--cpus=1", publishedBase,
    "sh", "-c", "id -u vscode; id -g vscode; awk -F: '$3 == " + process.getgid() + " { print $1 }' /etc/group",
  ])).trim().split("\n");
  assert.notEqual(Number(identity[0]), process.getuid(), "control must actually rewrite the UID");
  // The CLI script preserves the old GID if the requested GID belongs to a
  // different existing group; macOS's staff GID 20 collides with Alpine dialout.
  const expectedGid = identity[2] ? Number(identity[1]) : process.getgid();
  await docker([
    "buildx", "build", "--load", "-f", uidDockerfile, "-t", controlImage,
    "--build-arg", "BASE_IMAGE=" + publishedBase,
    "--build-arg", "REMOTE_USER=vscode", "--build-arg", "IMAGE_USER=vscode",
    "--build-arg", "NEW_UID=" + process.getuid(), "--build-arg", "NEW_GID=" + process.getgid(),
    workspace,
  ]);
  const rewritten = await docker([
    "run", "--rm", "--memory=512m", "--cpus=1", "--user", "vscode", controlImage,
    "sh", "-c", "id -u; id -g; stat -c '%u:%g' /home/vscode",
  ]);
  assert.equal(rewritten, `${process.getuid()}\n${expectedGid}\n${process.getuid()}:${expectedGid}\n`);

  // CLI 0.89.0 deliberately skips UID updates on macOS. A disposable Node
  // preloader exercises its Linux-host branch, using the actual host UID/GID.
  // It does not modify the installed CLI or claim normal macOS auto-rewriting.
  const configurationPath = workspace + "/.devcontainer/devcontainer.json";
  const configuration = JSON.parse(await readFile(configurationPath, "utf8"));
  configuration.remoteUser = "developer";
  configuration.updateRemoteUserUID = true;
  await writeFile(configurationPath, JSON.stringify(configuration, null, 2) + "\n");
  const preloader = workspace + "/force-linux-host.cjs";
  await writeFile(preloader, 'Object.defineProperty(process, "platform", { value: "linux" });\n');
  const forced = await execute(process.execPath, ["--require", preloader, cli, "up", "--workspace-folder", workspace, "--log-level", "debug"], options);
  const updated = JSON.parse(forced.stdout);
  assert.equal(updated.outcome, "success");
  containers.add(updated.containerId);
  const [updatedDetails] = JSON.parse(await docker(["inspect", updated.containerId]));
  images.add(updatedDetails.Config.Image);
  assert.notEqual(updatedDetails.Config.Image, base, "CLI must create the UID-derived image");
  const baseGroups = (await docker([
    "run", "--rm", "--memory=512m", "--cpus=1", base,
    "sh", "-c", "id -g developer; awk -F: '$3 == " + process.getgid() + " { print $1 }' /etc/group",
  ])).trim().split("\n");
  const localGid = baseGroups[1] ? Number(baseGroups[0]) : process.getgid();
  const expectedIdentity = `${process.getuid()}\n${localGid}\n${process.getuid()}:${localGid}\n`;
  const localIdentity = await docker([
    "exec", "--user", "developer", updated.containerId,
    "sh", "-c", "id -u; id -g; stat -c '%u:%g' /home/developer",
  ]);
  assert.equal(localIdentity, expectedIdentity);
  const execResult = await execute(process.execPath, ["--require", preloader, cli, "exec", "--workspace-folder", workspace, "sh", "-c", "printf uid-workspace-ok > .uid-workspace-proof; id -u; dockair-proof"], options);
  assert.equal(execResult.stdout, `${process.getuid()}\nfeature-option-ok`);
  assert.equal(await readFile(workspace + "/.uid-workspace-proof", "utf8"), "uid-workspace-ok");

  // Check modern Buildx directly as well as the CLI-generated update stage.
  const localUID = base.replace(/:latest$/, "") + "-local-uid";
  images.add(localUID);
  await docker([
    "buildx", "build", "--load", "-f", uidDockerfile, "-t", localUID,
    "--build-arg", "BASE_IMAGE=" + base, "--build-arg", "REMOTE_USER=developer",
    "--build-arg", "IMAGE_USER=root", "--build-arg", "NEW_UID=" + process.getuid(),
    "--build-arg", "NEW_GID=" + process.getgid(), workspace,
  ]);
  assert.equal(await docker([
    "run", "--rm", "--memory=512m", "--cpus=1", "--user", "developer", localUID,
    "sh", "-c", "id -u; id -g; stat -c '%u:%g' /home/developer",
  ]), expectedIdentity);
  console.log("UID published control: " + process.getuid() + ":" + expectedGid);
  console.log("UID local base: CLI update stage, home ownership and Feature exec pass");
} finally {
  const found = (await docker(["ps", "-aq", "--filter", "label=devcontainer.local_folder=" + workspace])).trim();
  for (const id of found.split(/\s+/).filter(Boolean)) containers.add(id);
  for (const id of containers) await docker(["rm", "--force", "--volumes", id]);
  for (const image of images) {
    const found = await docker(["image", "ls", "--format", "{{.Repository}}:{{.Tag}}"]);
    if (found.split("\n").some(reference => reference === image || reference === image + ":latest")) await docker(["image", "rm", image]);
  }
}
console.log("devcontainers-uid-control-ok: published and local-only UID rewrites, CLI-derived image and non-root Feature exec");

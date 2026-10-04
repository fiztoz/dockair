import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { readFile, writeFile, rm } from "node:fs/promises";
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
assert.equal(JSON.parse(await docker(["info", "--format", "{{json .}}"])).OperatingSystem, "DockAir on macOS");
const feature = "ghcr.io/devcontainers/features/common-utils:2";
const containers = new Set();
const images = new Set();
try {
  // The harness supplies its ordinary image fixture; this scenario replaces it
  // with a configuration actually downloaded and rendered by templates apply.
  await rm(workspace + "/.devcontainer", { recursive: true });
  const applied = JSON.parse(await devcontainer([
    "templates", "apply", "--workspace-folder", workspace,
    "--template-id", "ghcr.io/devcontainers/templates/alpine:3.5.0",
    "--template-args", JSON.stringify({ imageVariant: "3.22" }),
    "--features", JSON.stringify([{ id: feature, options: {
      installZsh: false, installOhMyZsh: false, upgradePackages: false, username: "none",
    } }]),
    "--omit-paths", JSON.stringify([".github/*"]),
  ]));
  assert.ok(applied.files.includes("./.devcontainer/devcontainer.json"));
  const path = workspace + "/.devcontainer/devcontainer.json";
  const rendered = await readFile(path, "utf8");
  assert.ok(rendered.includes("mcr.microsoft.com/devcontainers/base:alpine3.22"));
  assert.ok(rendered.includes(feature));
  // read-configuration parses the template's JSON-with-comments without a
  // custom parser. Keep the actual template image and registry Feature.
  const { configuration } = JSON.parse(await devcontainer(["read-configuration", "--workspace-folder", workspace]));
  Object.assign(configuration, {
    remoteUser: "root", updateRemoteUserUID: false, userEnvProbe: "none",
    runArgs: ["--memory=1g", "--cpus=1"],
    postCreateCommand: "printf 'registry-created\\n' >> .registry-created",
  });
  await writeFile(path, JSON.stringify(configuration, null, 2) + "\n");
  await writeFile(workspace + "/host-proof", "registry-workspace-ok");
  const up = async (frozen = false) => {
    const result = JSON.parse(await devcontainer([
      "up", "--workspace-folder", workspace, "--include-merged-configuration",
      ...(frozen ? ["--frozen-lockfile"] : []),
    ]));
    assert.equal(result.outcome, "success");
    assert.equal(result.remoteUser, "root");
    containers.add(result.containerId);
    return result;
  };
  const first = await up();
  const [details] = JSON.parse(await docker(["inspect", first.containerId]));
  images.add(details.Config.Image);
  assert.ok(details.Config.Image.startsWith("vsc-dockair-workspace-"));
  const metadata = JSON.parse(details.Config.Labels["devcontainer.metadata"]);
  assert.ok(metadata.some(entry => entry.id === feature));
  const lock = await readFile(workspace + "/.devcontainer/devcontainer-lock.json", "utf8");
  const locked = JSON.parse(lock).features[feature];
  assert.match(locked.integrity, /^sha256:[a-f0-9]{64}$/);
  assert.ok(locked.resolved.startsWith("ghcr.io/devcontainers/features/common-utils@sha256:"));
  const exec = args => devcontainer(["exec", "--workspace-folder", workspace, ...args]);
  assert.match(await exec(["git", "--version"]), /^git version /);
  assert.equal(await exec(["bash", "-c", "printf registry-bash-ok"]), "registry-bash-ok");
  assert.equal(await exec(["cat", "host-proof"]), "registry-workspace-ok");
  assert.equal(await readFile(workspace + "/.registry-created", "utf8"), "registry-created\n");
  assert.equal((await up(true)).containerId, first.containerId);
  await docker(["stop", "--time", "1", first.containerId]);
  assert.equal((await up(true)).containerId, first.containerId);
  assert.equal(await readFile(workspace + "/.registry-created", "utf8"), "registry-created\n");
  assert.equal(await readFile(workspace + "/.devcontainer/devcontainer-lock.json", "utf8"), lock);
  console.log("Registry Feature: " + JSON.stringify(locked));

  await docker(["rm", "--force", "--volumes", first.containerId]);
  containers.delete(first.containerId);
  await rm(workspace + "/.devcontainer", { recursive: true });
  const dockerfileTemplate = JSON.parse(await devcontainer([
    "templates", "apply", "--workspace-folder", workspace,
    "--template-id", "ghcr.io/devcontainers/templates/docker-existing-dockerfile:1.3.2",
    "--features", JSON.stringify([{ id: feature, options: {
      installZsh: false, installOhMyZsh: false, upgradePackages: false, username: "none",
    } }]), "--omit-paths", JSON.stringify([".github/*"]),
  ]));
  assert.ok(dockerfileTemplate.files.includes("./.devcontainer/devcontainer.json"));
  const secondConfiguration = JSON.parse(await devcontainer([
    "read-configuration", "--workspace-folder", workspace,
  ])).configuration;
  assert.equal(secondConfiguration.build.dockerfile, "Dockerfile");
  assert.equal(secondConfiguration.build.context, "..");
  Object.assign(secondConfiguration, {
    remoteUser: "root", updateRemoteUserUID: false, userEnvProbe: "none",
    runArgs: ["--memory=1g", "--cpus=1"],
  });
  await writeFile(path, JSON.stringify(secondConfiguration, null, 2) + "\n");
  await writeFile(workspace + "/.devcontainer/Dockerfile", "FROM alpine:3.22\nRUN printf existing-dockerfile-ok > /usr/local/share/template-proof\n");
  const second = await up();
  const [secondDetails] = JSON.parse(await docker(["inspect", second.containerId]));
  images.add(secondDetails.Config.Image);
  assert.equal(await exec(["cat", "/usr/local/share/template-proof"]), "existing-dockerfile-ok");
  assert.match(await exec(["git", "--version"]), /^git version /);
  assert.equal((await up(true)).containerId, second.containerId);
} finally {
  // Also discover partial-startup resources by the exact disposable workspace.
  const found = (await docker(["ps", "-aq", "--filter", "label=devcontainer.local_folder=" + workspace])).trim();
  for (const id of found.split(/\s+/).filter(Boolean)) containers.add(id);
  for (const id of containers) await docker(["rm", "--force", "--volumes", id]);
  for (const image of images) await docker(["image", "rm", image]);
}
console.log("devcontainers-registry-ok: Alpine and existing-Dockerfile OCI templates, options, registry Feature/digest lock, tools, workspace, frozen reuse and restart");

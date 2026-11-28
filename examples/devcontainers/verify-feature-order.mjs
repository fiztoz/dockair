import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { mkdir, symlink, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const execute = promisify(execFile);
const [root, binary, mode] = process.argv.slice(2);
assert.ok(mode === undefined || ["--transitive-oci", "--editor-transitive-oci"].includes(mode));
const editor = mode === "--editor-transitive-oci";
const transitive = mode !== undefined;
assert.ok(root?.startsWith("/private/tmp/dockair-test-") && binary?.startsWith("/"));
const workspace = join(root, "workspace");
const config = join(workspace, ".devcontainer");
const socket = join(root, "docker.sock");
const token = randomUUID();
const owner = (transitive ? "test.dockair.transitive-features=" : "test.dockair.feature-order=") + token;
const host = Object.fromEntries(["PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_ALL"]
  .filter(key => process.env[key]).map(key => [key, process.env[key]]));
const env = { ...host, HOME: join(root, "home"), DOCKER_CONFIG: join(root, "docker"),
  DOCKER_HOST: "unix://" + socket, DOCKER_BUILDKIT: "1", TMPDIR: join(root, "tmp") };
for (const dir of [env.HOME, env.DOCKER_CONFIG, env.TMPDIR]) await mkdir(dir, { mode: 0o700 });
const plugins = join(env.DOCKER_CONFIG, "cli-plugins");
await mkdir(plugins);
await symlink(process.env.DOCKAIR_TEST_BUILDX_PATH, join(plugins, "docker-buildx"));
await mkdir(config, { recursive: true });
const base = "mcr.microsoft.com/devcontainers/base:alpine3.22";
await writeFile(join(config, "Dockerfile"), "FROM " + base + "\n");
const configure = features => writeFile(join(config, "devcontainer.json"), JSON.stringify({
  build: { dockerfile: "Dockerfile", options: ["--network=none"] },
  features,
  runArgs: ["--network=none", "--pull=never", "--cpus=1", editor ? "--memory=2g" : "--memory=512m", "--label", owner],
  ...(editor && { shutdownAction: "none", workspaceFolder: "/workspaces/workspace",
    workspaceMount: "source=${localWorkspaceFolder},target=/workspaces/workspace,type=bind" }),
  remoteUser: "vscode", updateRemoteUserUID: false, userEnvProbe: "none",
}));
async function localFeatures() {
  await configure({ "./features/consumer": {}, "./features/producer": { value: token } });
  const features = join(config, "features");
  for (const id of ["consumer", "producer"]) await mkdir(join(features, id), { recursive: true });
  const consumer = { id: "consumer", version: "1.0.0", name: "Consume producer output" };
  const consumerManifest = join(features, "consumer/devcontainer-feature.json");
  await writeFile(consumerManifest, JSON.stringify(consumer));
  await writeFile(join(features, "producer/devcontainer-feature.json"), JSON.stringify({
    id: "producer", version: "1.0.0", name: "Write a build token",
    options: { value: { type: "string", default: "unused" } },
  }));
  await writeFile(join(features, "producer/install.sh"), [
    "#!/bin/sh", "set -eu", "mkdir -p /usr/local/share/dockair-order",
    'printf "%s\\n" "$VALUE" > /usr/local/share/dockair-order/token',
    'printf "producer\\n" > /usr/local/share/dockair-order/sequence',
  ].join("\n") + "\n", { mode: 0o755 });
  await writeFile(join(features, "consumer/install.sh"), [
    "#!/bin/sh", "set -eu", 'dir=/usr/local/share/dockair-order',
    'test -s "$dir/token" || { echo dockair-consumer-missing-producer >&2; exit 42; }',
    'cat "$dir/token" > "$dir/consumed"', 'printf "consumer\\n" >> "$dir/sequence"',
  ].join("\n") + "\n", { mode: 0o755 });
  return { consumer, consumerManifest };
}

const cli = fileURLToPath(new URL("node_modules/@devcontainers/cli/devcontainer.js", import.meta.url));
const opts = { cwd: workspace, env, timeout: 90_000, maxBuffer: 8 * 1024 * 1024 };
const docker = async args => (await execute("docker", args, opts)).stdout;
const dev = async (action, args) => (await execute(process.execPath, [cli, action,
  "--workspace-folder", workspace, "--user-data-folder", join(root, "client-data"), ...args], opts)).stdout;
const gateway = async action => execute(binary, [action, "--data-dir", join(root, "state"), "--socket", socket],
  { ...opts, env: { ...host, DOCKAIR_DEFAULT_NETWORK_ANCHOR: "0" } });
// Use the cached base and BuildKit's bundled Dockerfile frontend for this offline fixture.
const up = () => dev("up", ["--omit-syntax-directive", "--log-level", "debug"]);
const ids = async () => (await docker(["ps", "-aq", "--filter", "label=" + owner])).trim().split(/\s+/).filter(Boolean);

let registry;
let ownsEditorCache = false;
await gateway("start");
try {
  assert.equal(JSON.parse(await docker(["info", "--format", "{{json .}}"])).OperatingSystem, "DockAir on macOS");
  if (transitive) {
    const { transitiveFeatureRegistry } = await import("./transitive-feature-registry.mjs");
    registry = await transitiveFeatureRegistry({ root, host, env, cli, token });
    opts.env = registry.clientEnv;
    await configure({ [registry.artifacts.consumer.tag]: {} });
  } else {
    const { consumerManifest, consumer } = await localFeatures();
    await assert.rejects(up, error => {
      assert.match(String(error.stderr), /dockair-consumer-missing-producer/);
      return true;
    });
    assert.deepEqual(await ids(), []);
    console.log("Without an ordering declaration, the consumer installer reported the missing producer.");

    await writeFile(consumerManifest, JSON.stringify({ ...consumer, installsAfter: ["./features/producer"] }));
  }
  let containerId;
  if (editor) {
    assert.deepEqual(await ids(), []);
    assert.ok(!(await docker(["volume", "ls", "--quiet"])).split("\n").includes("vscode"));
    ownsEditorCache = true;
    const script = fileURLToPath(new URL("../../runtime/pod/verify_pod_editor.py", import.meta.url));
    const proof = JSON.parse((await execute("python3", ["-B", script, root,
      join(host.HOME, ".vscode/extensions"), token], { ...opts, timeout: 660_000 })).stdout);
    assert.equal(proof.command, "remote-containers.reopenInContainer");
    assert.equal(proof.document_saves, 2);
    assert.equal(proof.uid, 1000);
    await registry.verify(config);
    console.log("Installed VS Code Feature workspace: " + JSON.stringify(proof));
    const active = await ids();
    assert.equal(active.length, 1);
    [containerId] = active;
  } else {
    const result = JSON.parse(await up());
    assert.equal(result.outcome, "success");
    assert.equal(result.remoteUser, "vscode");
    containerId = result.containerId;
  }
  const [inspection] = JSON.parse(await docker(["inspect", containerId]));
  const tag = "vsc-workspace-" + createHash("sha256").update(workspace).digest("hex");
  assert.equal(inspection.Config.Image.replace(/:latest$/, ""), tag);
  assert.equal(inspection.HostConfig.NetworkMode, "none");
  const command = ["sh", "-ec", "cd /usr/local/share/dockair-order && id -u && "
    + (transitive ? "uname -m && " : "") + "cat sequence " + (transitive ? "consumer" : "consumed")];
  const proof = editor ? await docker(["exec", "--user", "vscode", containerId, ...command]) : await dev("exec", command);
  if (transitive) {
    assert.equal(proof, "1000\naarch64\nproducer\nintermediate\nconsumer\n" + token + "/intermediate/consumer\n");
    if (!editor) await registry.verify(config);
    console.log("UID 1000 read the fresh producer token after the intermediate and consumer installers transformed it.");
  } else {
    assert.equal(proof, "1000\nproducer\nconsumer\n" + token + "\n");
    console.log("Adding installsAfter made the producer install first. UID 1000 read the consumer's copy of its fresh token.");
  }
} finally {
  try {
    for (const id of await ids()) await docker(["rm", "-f", "-v", id]);
    if (ownsEditorCache && (await docker(["volume", "ls", "--quiet"])).split("\n").includes("vscode")) {
      await docker(["volume", "rm", "vscode"]);
    }
  } finally {
    try { await gateway("stop"); } finally { await registry?.close(); }
  }
}
console.log(editor ? "devcontainers-editor-transitive-features-ok"
  : transitive ? "devcontainers-transitive-features-ok" : "devcontainers-feature-order-ok");

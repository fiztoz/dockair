import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdir, readFile, realpath, symlink, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const [root, binary] = process.argv.slice(2);
assert.match(root, /^\/private\/tmp\/dockair-test-[a-f0-9]{12}$/u);
assert.equal(await realpath(root), root);
assert.ok(binary?.startsWith("/"));
const workspace = join(root, "workspace");
const config = join(workspace, ".devcontainer");
const payload = join(workspace, "sibling input");
const socket = join(root, "docker.sock");
const token = randomUUID();
const label = "test.dockair.outside-docker";
const owner = label + "=" + token;
const sibling = "dev-sibling-" + token;
const feature = "ghcr.io/devcontainers/features/docker-outside-of-docker:1.10.3";
const allowed = Object.fromEntries(["PATH", "USER", "LOGNAME", "LANG", "LC_ALL"]
  .filter(k => process.env[k]).map(k => [k, process.env[k]]));
const env = { ...allowed, HOME: join(root, "home"), TMPDIR: join(root, "tmp"), XDG_CONFIG_HOME: join(root, "home", ".config"),
  DOCKER_CONFIG: join(root, "docker-config"), DOCKER_HOST: "unix://" + socket, DOCKER_BUILDKIT: "1",
  GIT_CONFIG_NOSYSTEM: "1", GIT_CONFIG_GLOBAL: "/dev/null", BUILDKIT_PROGRESS: "plain" };
for (const dir of [env.HOME, env.TMPDIR, env.DOCKER_CONFIG, env.XDG_CONFIG_HOME, config, payload]) {
  await mkdir(dir, { recursive: true, mode: 0o700 });
}
// A nonempty isolated auth map prevents Docker and the Dev Containers CLI from auto-selecting a host credential helper.
await writeFile(join(env.DOCKER_CONFIG, "config.json"), JSON.stringify({ auths: { "dockair.invalid": {} } }));
const plugins = join(env.DOCKER_CONFIG, "cli-plugins");
await mkdir(plugins);
await symlink(process.env.DOCKAIR_TEST_BUILDX_PATH, join(plugins, "docker-buildx"));
await writeFile(join(payload, "source"), token + "\n");
await writeFile(join(config, "devcontainer.json"), JSON.stringify({
  image: "swift:6.3-noble", containerUser: "root", remoteUser: "root", updateRemoteUserUID: false, userEnvProbe: "none",
  features: { [feature]: { moby: false, installDockerBuildx: false, dockerDashComposeVersion: "none",
    installDockerComposeSwitch: false } },
  // This is the upstream Feature's rootless-host override: its own entrypoint exposes the Docker client socket.
  mounts: [{ type: "bind", source: socket, target: "/var/run/docker-host.sock" }],
  remoteEnv: { LOCAL_WORKSPACE_FOLDER: "${localWorkspaceFolder}" },
  runArgs: ["--network=none", "--pull=never", "--cpus=1", "--memory=512m", "--label", owner],
}));
const execute = promisify(execFile);
async function run(executable, args, timeout = 60_000, environment = env) {
  try {
    return (await execute(executable, args, { env: environment, cwd: workspace, timeout, maxBuffer: 16 * 1024 * 1024 })).stdout;
  } catch (error) {
    throw new Error(executable + " " + args.slice(0, 2).join(" ") + " failed: " + String(error.stderr || error.message).slice(-8000));
  }
}
const gateway = action => run(binary, [action, "--data-dir", join(root, "state"), "--socket", socket],
  60_000, { ...allowed, HOME: process.env.HOME, DOCKER_CONFIG: env.DOCKER_CONFIG, DOCKAIR_DEFAULT_NETWORK_ANCHOR: "0" });
const docker = (...args) => run("docker", args);
const cli = fileURLToPath(new URL("node_modules/@devcontainers/cli/devcontainer.js", import.meta.url));
const dev = (action, args) => run(process.execPath, [cli, action, "--workspace-folder", workspace, "--user-data-folder",
  join(root, "client-data"), ...args], action === "up" ? 720_000 : 75_000);
const inside = (...args) => dev("exec", args);
const owned = async () => (await docker("ps", "-aq", "--no-trunc", "--filter", "label=" + owner)).trim().split(/\s+/u).filter(Boolean);

async function sameHostPath(actual, expected) {
  assert.ok(typeof actual === "string" && actual.startsWith("/"), "Missing absolute host path for " + expected);
  assert.equal(await realpath(actual), await realpath(expected));
}

await gateway("start");
try {
  assert.equal(JSON.parse(await docker("info", "--format", "{{json .}}")).OperatingSystem, "DockAir on macOS");
  assert.deepEqual(await owned(), []);
  const up = JSON.parse(await dev("up", ["--omit-syntax-directive", "--include-merged-configuration"]));
  assert.equal(up.outcome, "success");
  const [parent] = JSON.parse(await docker("inspect", up.containerId));
  assert.equal(parent.Config.Labels[label], token);
  assert.equal(parent.Config.Image.replace(/^docker\.io\/library\//u, "").replace(/:latest$/u, ""), process.env.DOCKAIR_TEST_BUILD_TAG);
  assert.equal(parent.HostConfig.NetworkMode, "none");
  assert.ok(!parent.HostConfig.Privileged && !parent.HostConfig.CapAdd?.length);
  assert.ok(parent.HostConfig.SecurityOpt.includes("label=disable"));
  await sameHostPath(parent.Mounts.find(m => m.Destination === "/var/run/docker-host.sock")?.Source, socket);
  assert.ok(JSON.parse(parent.Config.Labels["devcontainer.metadata"]).some(m => m.id === feature));
  const locked = JSON.parse(await readFile(join(config, "devcontainer-lock.json"), "utf8")).features[feature];
  assert.match(locked.resolved, /^ghcr\.io\/devcontainers\/features\/docker-outside-of-docker@sha256:[a-f0-9]{64}$/u);
  const remotePath = (await inside("printenv", "LOCAL_WORKSPACE_FOLDER")).trim();
  await sameHostPath(remotePath, workspace);
  await inside("sh", "-ec", "test -S /var/run/docker.sock && test ! -e /sys/fs/selinux/enforce");
  const version = JSON.parse(await inside("docker", "version", "--format", "{{json .}}"));
  assert.equal(version.Client.Os, "linux");
  assert.equal(version.Server.Os, "linux");
  // The inner CLI sends a host path from upstream's documented LOCAL_WORKSPACE_FOLDER convention.
  const id = (await inside("docker", "create", "--name", sibling, "--pull", "never", "--network", "none", "--label", owner,
    "--mount", "type=bind,source=" + join(remotePath, "sibling input") + ",target=/task",
    "alpine:3.22", "sh", "-ec", 'read -r input < /task/source; printf "sibling-%s\\n" "$input" | tee /task/result')).trim();
  assert.match(id, /^[a-f0-9]{64}$/u);
  assert.notEqual(id, parent.Id);
  assert.equal(await inside("docker", "start", "-a", id), "sibling-" + token + "\n");
  const [nested] = JSON.parse(await inside("docker", "inspect", id));
  const [host] = JSON.parse(await docker("inspect", id));
  for (const record of [nested, host]) {
    assert.equal(record.Id, id);
    assert.equal(record.Name, "/" + sibling);
    assert.equal(record.Config.Labels[label], token);
    assert.equal(record.State.Status, "exited");
    assert.equal(record.State.ExitCode, 0);
    await sameHostPath(record.Mounts.find(m => m.Destination === "/task")?.Source, payload);
  }
  assert.equal(await readFile(join(payload, "result"), "utf8"), "sibling-" + token + "\n");
  assert.equal(await inside("cat", "sibling input/result"), "sibling-" + token + "\n");
  await inside("docker", "rm", id);
  assert.deepEqual(await owned(), [parent.Id]);
  console.log("devcontainers-outside-docker-ok", JSON.stringify({
    feature: locked.resolved, client: version.Client.Version, parent: parent.Id, sibling: id, exit: nested.State.ExitCode,
  }));
} finally {
  try {
    for (const id of await owned()) await docker("rm", "-f", "-v", id);
    assert.deepEqual(await owned(), []);
  } finally {
    await gateway("stop");
  }
}

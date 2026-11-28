import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { lstat, mkdir, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const execute = promisify(execFile);
const [root, binary] = process.argv.slice(2);
assert.ok(root?.startsWith("/private/tmp/dockair-test-") && binary?.startsWith("/"));
const workspace = join(root, "workspace");
const socket = join(root, "docker.sock");
const owner = "test.dockair.shell-probe=" + randomUUID();
const baseEnv = Object.fromEntries(["PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_ALL"]
  .filter(key => process.env[key]).map(key => [key, process.env[key]]));
const env = { ...baseEnv, HOME: join(root, "home"), DOCKER_CONFIG: join(root, "docker"),
  DOCKER_HOST: "unix://" + socket, TMPDIR: join(root, "tmp") };
for (const path of [env.HOME, env.DOCKER_CONFIG, env.TMPDIR]) await mkdir(path, { mode: 0o700 });
await mkdir(join(workspace, ".devcontainer"), { recursive: true, mode: 0o755 });
await writeFile(join(workspace, ".devcontainer", "devcontainer.json"), JSON.stringify({
  image: "node:22-alpine", containerUser: "node", remoteUser: "node", updateRemoteUserUID: false,
  runArgs: ["--pull=never", "--network=none", "--cpus=1", "--memory=384m", "--label", owner,
    "--group-add", "4242", "--group-add", "4343"],
}));
const cli = fileURLToPath(new URL("node_modules/@devcontainers/cli/devcontainer.js", import.meta.url));
const options = { env, timeout: 60_000, maxBuffer: 4 * 1024 * 1024 };
const docker = async args => (await execute("docker", args, options)).stdout;
const dev = async (action, args = []) => (await execute(process.execPath, [cli, action,
  "--workspace-folder", workspace, "--user-data-folder", join(root, "client-data"), ...args], options)).stdout;
const gateway = async action => execute(binary, [action, "--data-dir", join(root, "state"), "--socket", socket],
  { ...options, env: { ...baseEnv, DOCKAIR_DEFAULT_NETWORK_ANCHOR: "0" } });
const profile = [
  'export DOCKAIR_PROFILE_TOKEN="$(cat /home/node/.profile-token)"',
  'export PATH="/home/node/.local/bin:$PATH"',
  'case $- in *i*) export DOCKAIR_PROFILE_INTERACTIVE=yes ;; esac',
].join("\n");
const proof = [
  "#!/bin/sh",
  'printf "%s|%s|%s|%s\\n" "$(id -u)" "$DOCKAIR_PROFILE_TOKEN" "$DOCKAIR_PROFILE_INTERACTIVE" "$(command -v dockair-profile-tool)"',
].join("\n");
const absent = 'test -z "$DOCKAIR_PROFILE_TOKEN" && ! command -v dockair-profile-tool';

async function identity(id) {
  const [inspect] = JSON.parse(await docker(["inspect", id]));
  assert.equal(inspect.State.Running, true);
  assert.deepEqual(inspect.HostConfig.GroupAdd, ["4242", "4343"]);
  return [inspect.Id, inspect.State.StartedAt, (await docker(["exec", id, "cat", "/proc/sys/kernel/random/boot_id"])).trim()];
}

async function verify(id, stage) {
  const token = randomUUID();
  await docker(["exec", "--user", "node", id, "sh", "-ec",
    'printf "%s\\n" "$1" > /home/node/.profile-token', "rotate", token]);
  await docker(["exec", "--user", "node", id, "sh", "-ec", absent]);
  await dev("exec", ["--default-user-env-probe", "none", "sh", "-ec", absent]);
  const result = (await dev("exec", ["sh", "-ec", "dockair-profile-tool"])).trim();
  assert.equal(result, ["1000", token, "yes", "/home/node/.local/bin/dockair-profile-tool"].join("|"));
  console.log(stage + ": default login-interactive probe supplied the fresh token and tool to UID 1000; both controls lacked them");

  const groupProof = (await dev("exec", ["sh", "-ec", [
    'test "$(id -u)" = 1000',
    'awk \'/^Groups:/ { print substr($0, 8) }\' /proc/1/status',
    "id -G",
    "cat /tmp/group-proof/granted",
    "test -f /tmp/group-proof/other",
    "if cat /tmp/group-proof/other 2>/dev/null; then exit 1; fi",
  ].join("\n")])).trim().split("\n");
  assert.equal(groupProof.length, 3);
  for (const observed of groupProof.slice(0, 2)) {
    const gids = observed.trim().split(/\s+/);
    assert.ok(gids.includes("4242") && gids.includes("4343") && !gids.includes("4344"), observed);
  }
  assert.equal(groupProof[2], "group-readable");
  console.log(stage + ": PID 1 and remote user have groups 4242 and 4343; UID 1000 read the group-only file and was denied the 4344 control");
}

await gateway("start");
try {
  assert.equal(JSON.parse(await docker(["info", "--format", "{{json .}}"])).OperatingSystem, "DockAir on macOS");
  const up = JSON.parse(await dev("up"));
  assert.equal(up.outcome, "success");
  assert.equal(up.remoteUser, "node");
  const id = up.containerId;
  const before = await identity(id);
  await docker(["exec", "--user", "root", id, "sh", "-ec", [
    "mkdir -m 755 /tmp/group-proof",
    "cd /tmp/group-proof",
    "printf '%s\\n' group-readable > granted",
    "printf '%s\\n' other-group > other",
    "chown 0:4242 granted",
    "chown 0:4344 other",
    "chmod 440 granted other",
  ].join("\n")]);
  await docker(["exec", "--user", "node", id, "sh", "-ec", [
    "mkdir -p /home/node/.local/bin",
    'printf "%s\\n" "$1" > /home/node/.profile',
    'printf "%s\\n" "$2" > /home/node/.local/bin/dockair-profile-tool',
    "chmod 755 /home/node/.local/bin/dockair-profile-tool",
  ].join("\n"), "setup", profile, proof]);
  await verify(id, "Before restart");
  await gateway("stop");
  await assert.rejects(lstat(socket), { code: "ENOENT" });
  await gateway("start");
  assert.deepEqual(await identity(id), before);
  await verify(id, "After restart");
} finally {
  // A failure between stop and start still leaves the private gateway available for teardown.
  await gateway("start");
  try {
    const ids = (await docker(["ps", "-aq", "--filter", "label=" + owner])).trim().split(/\s+/).filter(Boolean);
    for (const id of ids) await docker(["rm", "-f", "-v", id]);
  } finally {
    await gateway("stop");
  }
}
console.log("devcontainers-default-shell-probe-ok");

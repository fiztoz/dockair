// Keep the developer's checkout inside one ext4 named volume across disposable Dev Containers.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { chmod, mkdir, readdir, readFile, realpath, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const execute = promisify(execFile);
const [root, binary] = process.argv.slice(2);
assert.match(root ?? "", /^\/private\/tmp\/dockair-test-[\w-]+$/);
assert.equal(await realpath(root), root);
assert.deepEqual(await readdir(root), [], "use a fresh fixture directory");
assert.ok(binary?.startsWith("/"));
const token = randomUUID(), label = "test.dockair.volume-workspace", owner = label + "=" + token;
const image = "mcr.microsoft.com/devcontainers/base:alpine3.22", volume = "workspace-" + token;
const remote = "/workspaces/project", workspace = join(root, "workspace");
const seed = join(root, "seed"), source = join(root, "source"), socket = join(root, "docker.sock");
const host = Object.fromEntries(["PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_ALL"]
  .filter(key => process.env[key]).map(key => [key, process.env[key]]));
const env = { ...host, HOME: join(root, "home"), TMPDIR: join(root, "tmp"),
  GIT_CONFIG_NOSYSTEM: "1", GIT_CONFIG_GLOBAL: "/dev/null", DOCKER_HOST: "unix://" + socket,
  DOCKER_CONFIG: join(root, "docker") };
for (const dir of [env.HOME, env.TMPDIR, env.DOCKER_CONFIG, source]) await mkdir(dir, { mode: 0o700 });
await mkdir(seed, { mode: 0o755 });
await mkdir(join(workspace, ".devcontainer"), { recursive: true });
const options = { env, timeout: 90_000, maxBuffer: 4 * 1024 * 1024 };
const run = async (command, args) => (await execute(command, args, options)).stdout;
const docker = args => run("docker", args);
const git = args => run("git", ["-C", source, ...args]);
const cli = fileURLToPath(new URL("node_modules/@devcontainers/cli/devcontainer.js", import.meta.url));
const dev = (action, args = []) => run(process.execPath, [cli, action,
  "--workspace-folder", workspace, "--user-data-folder", join(root, "client-data"), ...args]);
const inGuest = args => dev("exec", args);
const gateway = action => execute(binary, [action, "--data-dir", join(root, "state"), "--socket", socket],
  { ...options, env: { ...host, DOCKAIR_DEFAULT_NETWORK_ANCHOR: "0" } });

await git(["init", "--initial-branch=main"]);
await writeFile(join(source, "greet.sh"), "#!/bin/sh\nprintf '%s\\n' 'hello from the volume'\n", { mode: 0o755 });
await writeFile(join(source, "revision"), token + "\n");
await git(["add", "greet.sh", "revision"]);
await git(["-c", "user.name=DockAir Fixture", "-c", "user.email=fixture@example.invalid",
  "commit", "-m", "Add starter command"]);
const commit = (await git(["rev-parse", "HEAD"])).trim();
await git(["bundle", "create", join(seed, "starter.bundle"), "--all"]);
await chmod(join(seed, "starter.bundle"), 0o644);
await writeFile(join(workspace, ".devcontainer/devcontainer.json"), JSON.stringify({
  image, remoteUser: "vscode", updateRemoteUserUID: false, userEnvProbe: "none",
  workspaceFolder: remote, workspaceMount: "type=volume,source=" + volume + ",target=" + remote,
  mounts: ["type=bind,source=" + seed + ",target=/seed,readonly"],
  runArgs: ["--network=none", "--pull=never", "--cpus=1", "--memory=384m", "--label", owner],
  postCreateCommand: ["sh", "-ec", 'if [ ! -d .git ]; then sudo -n chown "$(id -u):$(id -g)" . && git clone --quiet /seed/starter.bundle .; fi'],
}, null, 2));

async function open(args = []) {
  const result = JSON.parse(await dev("up", args));
  assert.equal(result.outcome, "success");
  assert.equal(result.remoteWorkspaceFolder, remote);
  assert.equal(result.remoteUser, "vscode");
  const [container] = JSON.parse(await docker(["inspect", result.containerId]));
  assert.equal(container.Config.Labels[label], token);
  const mount = container.Mounts.find(entry => entry.Destination === remote);
  assert.ok(mount && mount.Type === "volume" && mount.Name === volume && mount.RW);
  const mounts = (await inGuest(["cat", "/proc/self/mountinfo"])).split("\n");
  assert.ok(mounts.some(row => row.split(" ")[4] === remote && row.includes(" - ext4 ")));
  assert.equal((await inGuest(["sh", "-ec", "pwd; id -un; git rev-parse HEAD; ./greet.sh"])).trim(),
    [remote, "vscode", commit, "hello from the volume"].join("\n"));
  return result.containerId;
}

await gateway("start");
try {
  assert.equal(JSON.parse(await docker(["info", "--format", "{{json .}}"])).OperatingSystem, "DockAir on macOS");
  await docker(["image", "inspect", image]); // Require a cached image before the CLI resolves it.
  assert.equal((await docker(["volume", "create", "--driver", "local", "--opt", "type=ext4", "--opt", "size=128M",
    "--label", owner, volume])).trim(), volume);
  const [disk] = JSON.parse(await docker(["volume", "inspect", volume]));
  assert.equal(disk.Labels[label], token);
  assert.equal(disk.Options.type, "ext4");
  const first = await open();
  assert.equal((await inGuest(["git", "status", "--porcelain"])).trim(), "");

  // Two processes in the guest. The reader primes both names, then makes its first read after the writer's rename.
  const edit = randomUUID();
  const renameCheck = [
    'before=$(mktemp -d); mkfifo "$before/ready" "$before/changed"',
    '(',
    '  primed=yes; test "$(cat revision)" = "$1" && test ! -e renamed || primed=no',
    '  echo ready > "$before/ready"; read -r ack < "$before/changed"; test "$primed" = yes',
    '  test ! -e revision && test "$(cat renamed)" = "$2"',
    ') & reader=$!',
    'read -r ready < "$before/ready"; printf "%s\\n" "$2" > replacement',
    'mv replacement revision; mv revision renamed; echo done > "$before/changed"; wait "$reader"',
    'printf "%s\\n" "$2" > notes; cat renamed',
  ].join("\n");
  assert.equal((await inGuest(["sh", "-ec", renameCheck, "rename", token, edit])).trim(), edit);
  const changed = await inGuest(["git", "status", "--porcelain"]);
  assert.deepEqual(changed.trimEnd().split("\n").sort(), [" D revision", "?? notes", "?? renamed"]);
  const second = await open(["--remove-existing-container"]);
  assert.notEqual(second, first);
  assert.equal(await inGuest(["git", "status", "--porcelain"]), changed);
  assert.equal(await inGuest(["cat", "renamed", "notes"]), edit + "\n" + edit + "\n");
  assert.equal(await readFile(join(source, "revision"), "utf8"), token + "\n");
  console.log(JSON.stringify({ first, second, volume, filesystem: "ext4", user: "vscode", commit,
    postRenameFirstRead: true, uncommittedChangesSurvived: true }));
} finally {
  try {
    const ids = (await docker(["ps", "-aq", "--filter", "label=" + owner])).trim().split(/\s+/).filter(Boolean);
    for (const id of ids) await docker(["rm", "-f", "-v", id]);
    const volumes = (await docker(["volume", "ls", "-q", "--filter", "label=" + owner])).trim().split(/\s+/).filter(Boolean);
    for (const name of volumes) {
      assert.equal(name, volume);
      const [disk] = JSON.parse(await docker(["volume", "inspect", name]));
      assert.equal(disk.Labels[label], token);
      await docker(["volume", "rm", name]);
    }
    assert.equal((await docker(["volume", "ls", "-q", "--filter", "label=" + owner])).trim(), "");
  } finally { await gateway("stop"); }
}
console.log("devcontainers-volume-workspace-ok");

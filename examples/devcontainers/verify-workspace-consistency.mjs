import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { access, mkdir, readFile, realpath, rename, stat, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const execute = promisify(execFile);
const [root, binary, subset] = process.argv.slice(2);
assert.ok(subset === undefined || subset === "--workspace-and-file");
assert.ok(root?.startsWith("/private/tmp/dockair-test-") && binary?.startsWith("/"));
const token = randomUUID(), owner = "test.dockair.workspace-consistency=" + token;
const cli = fileURLToPath(new URL("node_modules/@devcontainers/cli/devcontainer.js", import.meta.url));
const env = Object.fromEntries(["PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "TMPDIR"]
  .filter(key => process.env[key]).map(key => [key, process.env[key]]));
env.TMPDIR = join(root, "tmp");
env.DOCKER_CONFIG = join(root, "docker");
env.DOCKER_HOST = "unix://" + join(root, "docker.sock");
env.DOCKAIR_DEFAULT_NETWORK_ANCHOR = "0";
for (const path of [env.TMPDIR, env.DOCKER_CONFIG]) await mkdir(path, { mode: 0o700 });
const options = { env, timeout: 60_000, maxBuffer: 4 * 1024 * 1024 };
const docker = async args => (await execute("docker", args, options)).stdout;
const dev = async args => (await execute(process.execPath, [cli, ...args], options)).stdout;
const daemon = [binary, ["--data-dir", join(root, "state"), "--socket", join(root, "docker.sock")]];
const ids = async () => (await docker(["ps", "-aq", "--filter", "label=" + owner])).trim().split(/\s+/).filter(Boolean);
const ro = "/readonly-check";

async function visible(label, probe) {
  const start = performance.now();
  let attempts = 0, firstProbeMs;
  while (performance.now() - start < 12_000) {
    attempts++;
    const current = await probe();
    const ms = Math.round(performance.now() - start);
    firstProbeMs ??= ms;
    if (current) return { firstProbeCurrent: attempts === 1, firstProbeMs, ms, attempts };
    await new Promise(resolve => setTimeout(resolve, 100));
  }
  throw Error(label + " still stale after 12 seconds (" + attempts + " checks)");
}

async function verifyFiles(host, workspace, guest, label) {
  const rw = workspace + "/shared";
  const hostText = randomUUID(), guestText = randomUUID();
  const initial = randomUUID();
  await writeFile(join(host, "from-host"), initial);
  assert.equal(await guest(["cat", rw + "/from-host"]), initial);
  assert.equal(await guest(["cat", ro + "/from-host"]), initial);
  await writeFile(join(host, "from-host"), hostText);
  const currentContents = () => guest(["sh", "-c",
    'cat "$1/from-host" "$2/from-host" 2>/dev/null || true', "probe", rw, ro]);
  const update = await visible(label + " host overwrite", async () =>
    await currentContents() === hostText + hostText);
  const replacedText = randomUUID();
  await writeFile(join(host, "replacement"), replacedText);
  await rename(join(host, "replacement"), join(host, "from-host"));
  const replaced = await visible(label + " host atomic replacement", async () =>
    await currentContents() === replacedText + replacedText);
  await rename(join(host, "from-host"), join(host, "host-renamed"));
  const renamed = await visible(label + " host rename", async () => {
    const value = await guest(["sh", "-c",
      'if [ ! -e "$1/from-host" ] && [ ! -e "$2/from-host" ]; then cat "$1/host-renamed" "$2/host-renamed" 2>/dev/null || true; fi',
      "read-rename", rw, ro]);
    return value === replacedText + replacedText;
  });
  await guest(["sh", "-ec", 'printf %s "$1" > "$2/from-guest"', "create", initial, rw]);
  assert.equal(await readFile(join(host, "from-guest"), "utf8"), initial);
  await guest(["sh", "-ec", 'printf %s "$1" > "$2/from-guest"', "write", guestText, rw]);
  const guestUpdate = await visible(label + " guest overwrite", async () =>
    await readFile(join(host, "from-guest"), "utf8") === guestText);
  await guest(["sh", "-ec", 'sync "$1/from-guest"; mv "$1/from-guest" "$1/guest-renamed"', "sync-rename", rw]);
  const guestRename = await visible(label + " guest rename", async () => {
    try { await access(join(host, "from-guest")); return false; }
    catch (error) { if (error.code !== "ENOENT") throw error; }
    return await readFile(join(host, "guest-renamed"), "utf8") === guestText;
  });
  assert.equal(await guest(["cat", ro + "/guest-renamed"]), guestText);
  await guest(["rm", rw + "/guest-renamed"]);
  const guestDelete = await visible(label + " guest delete", async () => {
    try { await access(join(host, "guest-renamed")); return false; }
    catch (error) { if (error.code !== "ENOENT") throw error; return true; }
  });
  // A read-only mount of the same host source must reject mutations, even for guest root.
  for (const command of [
    'printf x > "$1/forbidden"', 'printf x >> "$1/host-renamed"', 'mv "$1/host-renamed" "$1/moved"', 'rm "$1/host-renamed"',
  ]) {
    await assert.rejects(guest(["sh", "-c", command, "readonly", ro]),
      error => error.code !== 0 && /read-only file system/i.test(error.stdout + error.stderr), label + " " + command);
  }
  assert.equal(await readFile(join(host, "host-renamed"), "utf8"), replacedText);
  for (const file of ["forbidden", "moved"]) await assert.rejects(stat(join(host, file)), { code: "ENOENT" });
  // Use kernel-reported mountinfo, separate from the Docker configuration's advisory value.
  const info = (await guest(["cat", "/proc/self/mountinfo"])).split("\n");
  for (const [mount, expected] of [[workspace, "rw"], [ro, "ro"]]) {
    const fields = info.map(line => line.split(" ")).find(cols => cols[4] === mount);
    assert.ok(fields, label + ": missing Linux mount " + mount);
    assert.ok(fields[5].split(",").includes(expected), label + ": mount access " + fields[5]);
    assert.equal(fields[fields.indexOf("-") + 1], "virtiofs");
  }
  return { hostOverwrite: update, hostAtomicReplace: replaced, hostRename: renamed, guestOverwrite: guestUpdate, guestRename, guestDelete };
}

async function scenario(client, mode) {
  const label = client + "-" + (mode || "implicit");
  const host = join(root, label);
  await mkdir(host, { mode: 0o700 });
  const shared = join(host, "shared");
  await mkdir(shared, { mode: 0o700 });
  const devcontainers = client === "devcontainers";
  const rw = devcontainers ? "/workspaces/" + label : "/workspace";
  const wanted = mode || (devcontainers ? "cached" : "");
  const hint = wanted && ",consistency=" + wanted;
  const strict = mode === "consistent" || mode === "default";
  let id, guest;
  try {
    if (!devcontainers) {
      const mounts = client === "docker-short"
        ? ["-v", host + ":" + rw + ":rw," + wanted, "-v", shared + ":" + ro + ":ro," + wanted]
        : ["--mount", "type=bind,src=" + host + ",dst=" + rw + hint,
          "--mount", "type=bind,src=" + shared + ",dst=" + ro + ",readonly" + hint];
      id = (await docker(["run", "-d", "--name", "dockair-mount-" + randomUUID(), "--label", owner,
        "--network", "none", "--pull=never", "--memory", "256m", "--cpus", "1", ...mounts, "alpine:3.22", "sleep", "300"])).trim();
      guest = args => docker(["exec", id, ...args]);
    } else {
      const configuration = join(host, ".devcontainer");
      await mkdir(configuration, { mode: 0o700 });
      await writeFile(join(configuration, "devcontainer.json"), JSON.stringify({
        image: "alpine:3.22", remoteUser: "root", updateRemoteUserUID: false, userEnvProbe: "none",
        runArgs: ["--network=none", "--pull=never", "--memory=256m", "--cpus=1", "--label", owner],
        mounts: ["type=bind,source=${localWorkspaceFolder}/shared,target=" + ro + ",readonly" + hint],
      }));
      const up = JSON.parse(await dev(["up", "--workspace-folder", host, "--mount-workspace-git-root", "false",
        ...(mode ? ["--workspace-mount-consistency", mode] : [])]));
      assert.equal(up.outcome, "success");
      assert.equal(up.remoteWorkspaceFolder, rw);
      id = up.containerId;
      guest = args => dev(["exec", "--workspace-folder", host, ...args]);
    }
    assert.ok(!strict, "Unexpectedly accepted strict bind consistency");
    const [inspected] = JSON.parse(await docker(["inspect", id]));
    assert.equal(inspected.Config.Labels["test.dockair.workspace-consistency"], token);
    for (const [destination, readOnly] of [[rw, false], [ro, true]]) {
      const actual = inspected.Mounts.find(mount => mount.Destination === destination);
      if (client === "docker-short") {
        const mode = (readOnly ? "ro," : "rw,") + wanted;
        assert.ok(inspected.HostConfig.Binds.includes((readOnly ? shared : host) + ":" + destination + ":" + mode));
        assert.equal(actual.Mode, mode);
      } else {
        const requested = inspected.HostConfig.Mounts.find(mount => mount.Target === destination);
        assert.equal(requested.Source, readOnly ? shared : host);
        assert.equal(requested.Consistency || "", wanted);
        assert.equal(Boolean(requested.ReadOnly), readOnly);
      }
      assert.equal(actual.Type, "bind");
      assert.equal(actual.RW, !readOnly);
    }
    const timing = await verifyFiles(shared, rw, guest, label);
    console.log(JSON.stringify({ client, label, hint: wanted || "(omitted)", access: "virtiofs rw/ro",
      readOnlyRefusals: 4, ...timing }));
  } catch (error) {
    if (!strict || !/immediate host\/guest consistency/.test(error.stderr || error.message)) throw error;
    assert.deepEqual(await ids(), [], "Strict request created a container");
    console.log(JSON.stringify({ client, label, hint: wanted, result: "refused before container creation" }));
  } finally {
    for (const id of await ids()) await docker(["rm", "-f", "-v", id]);
  }
}

async function aliases(kind, first) {
  const name = kind + "-" + first, host = join(root, name);
  await mkdir(host, { mode: 0o700 });
  const file = kind !== "directory";
  const writeSource = file ? join(host, "write.txt") : host;
  const readSource = kind === "sibling-files" ? join(host, "read.txt") : writeSource;
  if (file) {
    await writeFile(writeSource, "original");
    await writeFile(readSource, "original");
  }
  const rw = file ? "/write-file" : "/write-dir";
  const ro = file ? "/read-file" : "/read-dir";
  const writePath = file ? rw : rw + "/output", readPath = file ? ro : ro + "/forbidden";
  const writeMount = "type=bind,src=" + writeSource + ",dst=" + rw;
  const readMount = "type=bind,src=" + readSource + ",dst=" + ro + ",readonly";
  const mounts = first === "ro" ? [readMount, writeMount] : [writeMount, readMount];
  try {
    const id = (await docker(["run", "-d", "--label", owner, "--network", "none", "--pull=never",
      "--memory", "256m", "--cpus", "1", ...mounts.flatMap(mount => ["--mount", mount]), "alpine:3.22", "sleep", "300"])).trim();
    const tryWrite = async (path, value) => {
      try { await docker(["exec", id, "sh", "-c", 'printf %s "$2" > "$1"', "probe", path, value]); return "wrote"; }
      catch (error) { return (error.stderr || error.stdout || error.message).trim(); }
    };
    const readOnlyWrite = await tryWrite(readPath, "forbidden");
    const writableWrite = await tryWrite(writePath, "permitted");
    console.log(JSON.stringify({ alias: name, readOnlyWrite, writableWrite }));
    assert.match(readOnlyWrite, /read-only file system|operation not permitted/i);
    assert.equal(writableWrite, "wrote");
    assert.equal(await readFile(file ? writeSource : join(host, "output"), "utf8"), "permitted");
    if (kind === "sibling-files") assert.equal(await readFile(readSource, "utf8"), "original");
    if (!file) await assert.rejects(access(join(host, "forbidden")), { code: "ENOENT" });
  } finally {
    for (const id of await ids()) await docker(["rm", "-f", "-v", id]);
  }
}

async function workspaceAndFile(directoryRO, fileRO, fileFirst, withDevcontainers = false) {
  const label = [withDevcontainers ? "dev" : "docker", directoryRO, fileRO, fileFirst].join("-");
  const checkout = join(root, "checkout-" + label);
  const workspace = join(checkout, "workspace");
  const child = join(workspace, "README.md");
  const sibling = join(workspace, "sibling");
  const outside = "outside-" + randomUUID();
  await mkdir(workspace, { recursive: true, mode: 0o700 });
  const seed = randomUUID();
  await writeFile(child, seed);
  await writeFile(sibling, seed);
  await writeFile(join(checkout, outside), seed);
  const target = "/workspace", alias = "/readme";
  const workspaceMount = "type=bind,source=" + workspace + ",target=" + target + (directoryRO ? ",readonly" : "");
  const fileMount = "type=bind,source=" + child + ",target=" + alias + (fileRO ? ",readonly" : "");
  const runArgs = ["--label", owner, "--network=none", "--pull=never", "--memory=256m", "--cpus=1"];
  try {
    let id, guest;
    if (withDevcontainers) {
      const configuration = join(workspace, ".devcontainer");
      await mkdir(configuration);
      await writeFile(join(configuration, "devcontainer.json"), JSON.stringify({
        image: "alpine:3.22", remoteUser: "root", updateRemoteUserUID: false, userEnvProbe: "none",
        workspaceFolder: target, workspaceMount, mounts: [fileMount], runArgs,
      }));
      const up = JSON.parse(await dev(["up", "--workspace-folder", workspace, "--mount-workspace-git-root", "false"]));
      assert.equal(up.outcome, "success");
      assert.equal(up.remoteWorkspaceFolder, target);
      id = up.containerId;
      guest = args => dev(["exec", "--workspace-folder", workspace, ...args]);
    } else {
      const mounts = fileFirst ? [fileMount, workspaceMount] : [workspaceMount, fileMount];
      id = (await docker(["run", "-d", ...runArgs, ...mounts.flatMap(m => ["--mount", m]),
        "alpine:3.22", "sleep", "300"])).trim();
      guest = args => docker(["exec", id, ...args]);
    }
    const [data] = JSON.parse(await docker(["inspect", id]));
    assert.equal(data.Config.Labels["test.dockair.workspace-consistency"], token);
    assert.equal(data.Id, id);
    for (const [dst, src, readOnly] of [[target, workspace, directoryRO], [alias, child, fileRO]]) {
      const row = data.Mounts.find(m => m.Destination === dst);
      assert.equal(row.Type, "bind");
      assert.equal(await realpath(row.Source), await realpath(src));
      assert.equal(row.RW, !readOnly);
    }
    let fileValue = seed, siblingValue = seed;
    async function check() {
      const tree = (await guest(["cat", "/proc/self/mountinfo"])).trim().split("\n").map(line => line.split(" "));
      for (const [dst, readOnly] of [[target, directoryRO], [alias, fileRO]]) {
        const bound = tree.filter(row => row[4] === dst);
        assert.equal(bound.length, 1, label + " mount " + dst);
        assert.equal(bound[0][bound[0].indexOf("-") + 1], "virtiofs");
        assert.ok(bound[0][5].split(",").includes(readOnly ? "ro" : "rw"));
      }
      assert.equal(await guest(["cat", alias, target + "/README.md", target + "/sibling"]), fileValue + fileValue + siblingValue);
      assert.equal(await readFile(join(checkout, outside), "utf8"), seed);
      // Neither the unrequested parent directory nor the VM's unified staging share may be reachable from the workload.
      await guest(["sh", "-ec", 'test ! -e "$1/../$2"; test ! -e /run/virtiofs', "scope", target, outside]);
    }
    async function write(path, readOnly) {
      const value = randomUUID();
      const command = ["sh", "-c", 'printf %s "$2" > "$1"', "write", path, value];
      if (readOnly) {
        await assert.rejects(guest(command), error => /read-only file system/i.test(error.stderr + error.stdout));
      } else {
        await guest(command);
        if (path.endsWith("/sibling")) siblingValue = value;
        else fileValue = value;
      }
      assert.equal(await readFile(child, "utf8"), fileValue);
      assert.equal(await readFile(sibling, "utf8"), siblingValue);
    }
    await check();
    await write(alias, fileRO);
    await write(target + "/README.md", directoryRO);
    await write(target + "/sibling", directoryRO);
    const boot = async () => (await guest(["cat", "/proc/sys/kernel/random/boot_id"])).trim();
    const before = await boot();
    assert.match(before, /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/);
    await docker(["restart", "-t", "1", id]);
    const after = await boot();
    assert.match(after, /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/);
    assert.notEqual(after, before);
    await check();
    console.log(JSON.stringify({ workspaceAndFile: label, id, before, after, directoryRO, fileRO }));
  } finally {
    for (const id of await ids()) await docker(["rm", "-f", "-v", id]);
    assert.deepEqual(await ids(), []);
  }
}

await execute("/usr/bin/codesign", ["--verify", "--strict", binary], options);
await execute(daemon[0], ["start", ...daemon[1]], options);
try {
  assert.equal(JSON.parse(await docker(["info", "--format", "{{json .}}"])).OperatingSystem, "DockAir on macOS");
  const cases = subset ? [] : [
    ...["", "cached", "consistent", "default", "delegated"].map(mode => ["docker", mode]),
    ["docker-short", "consistent"], ["docker-short", "delegated"],
    ...["", "consistent", "delegated"].map(mode => ["devcontainers", mode]),
  ];
  const failures = [];
  for (const [client, mode] of cases) {
    try { await scenario(client, mode); }
    catch (error) {
      console.error(client, mode || "default", error.message, error.stderr || "");
      failures.push(error);
    }
  }
  for (const kind of subset ? [] : ["directory", "same-file", "sibling-files"]) {
    for (const first of ["rw", "ro"]) {
      try { await aliases(kind, first); }
      catch (error) { console.error(kind, first, error.message); failures.push(error); }
    }
  }
  if (subset) {
    for (const directoryRO of [false, true]) {
      for (const fileRO of [false, true]) {
        for (const fileFirst of [false, true]) await workspaceAndFile(directoryRO, fileRO, fileFirst);
      }
    }
    await workspaceAndFile(true, false, false, true);
    console.log("devcontainers-workspace-and-file-ok");
  } else {
    await workspaceAndFile(false, true, false);
    await workspaceAndFile(true, false, true, true);
  }
  assert.deepEqual(await ids(), []);
  assert.equal(failures.length, 0, failures.length + " workspace scenarios failed");
  console.log("devcontainers-workspace-consistency-ok");
} finally {
  await execute(daemon[0], ["stop", ...daemon[1]], options);
}

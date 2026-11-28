import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { writeFile } from "node:fs/promises";
import { isAbsolute, join } from "node:path";
import { promisify } from "node:util";
import { assertDockairStatus, uniqueProject, validateVerifyRoot } from "../compose-watch/verify-lib.mjs";

const fixture = validateVerifyRoot(process.env, "compose-tmpfs");
await assertDockairStatus(fixture);
const [client, binary] = process.argv.slice(2);
assert.ok((client === "docker" && !binary) || (client === "dockair" && isAbsolute(binary)));
const file = join(fixture.root, "compose.yaml");
const project = uniqueProject("dockair-scratch");
const execute = promisify(execFile);
async function run(program, args) {
  return (await execute(program, args, { cwd: fixture.root, timeout: 90_000, maxBuffer: 512 * 1024 })).stdout.trim();
}
const docker = (...args) => run("docker", args);
const compose = (...args) => run(binary ?? "docker", [
  "compose", ...(binary ? ["--socket", fixture.socket] : []), "-p", project, "-f", file, ...args,
]);
const command = "    command: [sleep, '3600']";
const base = ["services:", "  worker:", "    image: python:3.12-alpine", "    pull_policy: never", "    network_mode: none", command];
async function writeProject(shmMiB) {
  const config = base.concat(shmMiB ? [
    "    read_only: true", "    shm_size: " + shmMiB + "MiB", "    tmpfs:",
    "      - /tmp:rw,nosuid,size=8m,mode=1777",
    "    volumes:",
    "      - type: tmpfs", "        target: /var/tmp", "        tmpfs: {size: 16MiB, mode: 01770}",
    "      - type: tmpfs", "        target: /mnt", "        read_only: true", "        tmpfs: {size: 4MiB, mode: 0555}",
  ] : []);
  await writeFile(file, config.join("\n") + "\n");
}
const marker = randomUUID();
const key = "dockair-" + marker;
const memoryPaths = ["/tmp", "/var/tmp", "/dev/shm"];
const observe = [
  "import errno, json, os, pathlib, stat, sys",
  "assert os.geteuid() == 0",
  "mounts = {row[1]: (row[2], row[3].split(',')) for row in map(str.split, pathlib.Path('/proc/self/mounts').read_text().splitlines())}",
  "out = {}",
  "for path in ['/tmp', '/var/tmp', '/mnt', '/dev/shm']:",
  "    fs = os.statvfs(path)",
  "    fs_type, flags = mounts[path]",
  "    out[path] = dict(kind=fs_type, readonly=bool(fs.f_flag & os.ST_RDONLY), nosuid='nosuid' in flags,",
  "        mode=stat.S_IMODE(os.stat(path).st_mode), bytes=fs.f_frsize * fs.f_blocks)",
  "for path in ['/', '/mnt']:",
  "    try: (pathlib.Path(path) / sys.argv[1]).write_bytes(b'root write probe')",
  "    except OSError as e: assert e.errno == errno.EROFS, (path, e)",
  "    else: raise AssertionError('root write unexpectedly succeeded at ' + path)",
  "print(json.dumps(out))",
].join("\n");

async function inspect() {
  const [record] = JSON.parse(await docker("inspect", project + "-worker-1"));
  const prefix = client === "docker" ? "com.docker" : "com.dockair";
  assert.equal(record.Config.Labels[prefix + ".compose.project"], project);
  assert.equal(record.State.Running, true);
  return record;
}
const execPython = (id, user, code, ...args) => docker("exec", "--user", user, id, "python", "-c", code, ...args);
async function checkMounts(record, shmMiB) {
  const MiB = 1024 ** 2;
  assert.equal(record.HostConfig.ReadonlyRootfs, true);
  assert.equal(record.HostConfig.ShmSize, shmMiB * MiB);
  const observed = JSON.parse(await execPython(record.Id, "0", observe, key));
  for (const [path, size, mode, readonly] of [
    ["/tmp", 8, 0o1777, false], ["/var/tmp", 16, 0o1770, false], ["/mnt", 4, 0o555, true],
    ["/dev/shm", shmMiB, 0o1777, false],
  ]) {
    const fs = observed[path];
    assert.equal(fs.kind, "tmpfs", path);
    assert.equal(fs.bytes, size * MiB, path);
    assert.equal(fs.mode, mode, path);
    assert.equal(fs.readonly, readonly, path);
  }
  assert.equal(observed["/tmp"].nosuid, true);
  return observed;
}
const readMarkers = [
  "import json, pathlib, sys",
  "files = [pathlib.Path(p) / sys.argv[1] for p in sys.argv[2:]]",
  "print(json.dumps([p.read_text() if p.exists() else None for p in files]))",
].join("\n");
const writeMarker = "import pathlib,sys; (pathlib.Path(sys.argv[1]) / sys.argv[2]).write_text(sys.argv[3])";

assert.equal(await docker("ps", "-aq"), "");
await writeProject(12);
try {
  await compose("up", "-d", "--wait");
  const original = await inspect();
  await checkMounts(original, 12);
  for (const path of memoryPaths) {
    await execPython(original.Id, path === "/var/tmp" ? "0" : "nobody", writeMarker, path, key, marker);
  }
  await compose("up", "-d", "--wait");
  assert.equal((await inspect()).Id, original.Id);
  assert.deepEqual(JSON.parse(await execPython(original.Id, "0", readMarkers, key, ...memoryPaths)), memoryPaths.map(() => marker));

  await writeProject(24);
  await compose("up", "-d", "--wait");
  const replacement = await inspect();
  assert.notEqual(replacement.Id, original.Id);
  const mounts = await checkMounts(replacement, 24);
  assert.deepEqual(JSON.parse(await execPython(replacement.Id, "0", readMarkers, key, ...memoryPaths)), [null, null, null]);
  console.log(JSON.stringify({ client, project, first: original.Id, replacement: replacement.Id, rootWriteErrno: "EROFS", mounts }));
} finally {
  try {
    await compose("down", "--volumes");
  } catch (error) {
    await writeProject();
    await compose("down", "--volumes");
    throw error;
  }
  assert.equal(await docker("ps", "-aq"), "");
  assert.equal(await docker("volume", "ls", "-q"), "");
}
console.log("compose-tmpfs-ok client=" + client);

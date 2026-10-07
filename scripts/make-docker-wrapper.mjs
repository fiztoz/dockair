// Generate a selected-endpoint client without changing editor or Docker settings.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { mkdir, readFile, writeFile, chmod } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { promisify } from "node:util";
import { fileURLToPath } from "node:url";

const execute = promisify(execFile);
const root = dirname(dirname(fileURLToPath(import.meta.url)));
let socket = process.env.DOCKAIR_SOCKET ?? join(process.env.DOCKAIR_HOME ?? join(homedir(), ".dockair"), "docker.sock");
let output = join(root, "bin/docker-ide");
const args = process.argv.slice(2);
for (let index = 0; index < args.length; index += 2) {
  assert.ok(["--socket", "--output"].includes(args[index]) && args[index + 1],
    "usage: node make-docker-wrapper.mjs [--socket PATH] [--output PATH]");
  if (args[index] === "--socket") socket = args[index + 1];
  else output = args[index + 1];
}
socket = resolve(socket);
output = resolve(output);
const docker = process.env.DOCKAIR_DOCKER_BIN ?? (await execute("/usr/bin/which", ["docker"])).stdout.trim();
const quote = value => "'" + value.replaceAll("'", "'\\''") + "'";
const marker = "#!/bin/sh\n# DockAir selected endpoint wrapper.\n";
const previous = await readFile(output, "utf8").catch(error => {
  if (error.code === "ENOENT") return null;
  throw error;
});
assert.ok(previous === null || previous.startsWith(marker), "refusing to overwrite an unrelated file");
await mkdir(dirname(output), { recursive: true });
await writeFile(output, marker + [
  "unset DOCKER_CONTEXT",
  "export DOCKER_HOST=" + quote("unix://" + socket),
  "export DOCKAIR_DOCKER_BIN=" + quote(docker),
  "exec " + quote(process.execPath) + " " + quote(join(root, "scripts/docker-reconnect.mjs")) + ' "$@"', "",
].join("\n"), { mode: 0o700 });
await chmod(output, 0o700);
console.log("Docker endpoint: unix://" + socket);
console.log(JSON.stringify({ "dev.containers.dockerPath": output }, null, 2));

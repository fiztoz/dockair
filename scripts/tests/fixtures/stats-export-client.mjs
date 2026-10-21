// Real Docker CLI against an explicitly supplied, private fixture socket only.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { mkdirSync, readFileSync } from "node:fs";
import { request } from "node:http";
import { promisify } from "node:util";

assert.equal(process.versions.bun, undefined, "Use Node.js 26");
assert.equal(process.versions.node.split(".")[0], "26", "Use Node.js 26");
const [socket, running, stopped, docker, scratch] = process.argv.slice(2);
assert.ok(socket?.startsWith("/") && running && stopped && docker && scratch?.startsWith("/"),
  "expected private socket, two container names, Docker executable and scratch directory");
mkdirSync(scratch, { recursive: true });
const execute = promisify(execFile);
const cli = (...args) => execute(docker, ["--host", "unix://" + socket, ...args], {
  timeout: 15000, maxBuffer: 1024 * 1024,
});
const cliBuffer = (...args) => execute(docker, ["--host", "unix://" + socket, ...args], {
  timeout: 15000, maxBuffer: 1024 * 1024, encoding: "buffer",
});
const tarList = async file => (await execute("/usr/bin/tar", ["-tf", file], { timeout: 5000 })).stdout.split("\n");
const statsJSON = async name =>
  JSON.parse((await cli("stats", "--no-stream", "--format", "{{json .}}", name)).stdout);

// The sample is constant, so the CPU delta between frames is zero.
const live = await statsJSON(running);
assert.equal(live.Name, running);
assert.equal(live.CPUPerc, "0.00%");
assert.equal(live.MemUsage, "50MiB / 256MiB");
assert.equal(live.NetIO, "2.05kB / 1.02kB");
assert.equal(live.BlockIO, "4.1kB / 8.19kB");
assert.equal(live.PIDs, "3");

const idle = await statsJSON(stopped);
assert.equal(idle.Name, stopped);
assert.equal(idle.CPUPerc, "0.00%");
assert.equal(idle.MemUsage, "0B / 0B");
assert.equal(idle.NetIO, "0B / 0B");
assert.equal(idle.BlockIO, "0B / 0B");
assert.equal(idle.PIDs, "0");

const table = (await cli("stats", "--no-stream", running, stopped)).stdout;
assert.match(table, /NAME\s+CPU %\s+MEM USAGE \/ LIMIT/);
assert.match(table, new RegExp(`${running}\\s+0\\.00%\\s+50MiB / 256MiB`));
assert.match(table, new RegExp(`${stopped}\\s+0\\.00%\\s+0B / 0B`));

function streamFrames(path, count) {
  return new Promise((resolve, reject) => {
    const frames = [];
    let pending = "";
    const req = request({ socketPath: socket, method: "GET", path }, response => {
      assert.equal(response.statusCode, 200);
      response.setEncoding("utf8");
      response.on("data", chunk => {
        pending += chunk;
        let newline;
        while ((newline = pending.indexOf("\n")) >= 0 && frames.length < count) {
          const line = pending.slice(0, newline).trim();
          pending = pending.slice(newline + 1);
          if (line) frames.push(JSON.parse(line));
        }
        if (frames.length === count) { req.destroy(); resolve(frames); }
      });
      response.on("error", error => { if (frames.length < count) reject(error); });
    });
    req.setTimeout(10000, () => req.destroy(new Error("fixture stats stream timed out")));
    req.on("error", error => { if (frames.length < count) reject(error); });
    req.end();
  });
}
const [first, second] = await streamFrames(`/v1.45/containers/${encodeURIComponent(running)}/stats`, 2);
assert.equal(first.name, "/" + running);
assert.equal(first.precpu_stats.system_cpu_usage, undefined);
assert.ok(first.cpu_stats.system_cpu_usage > 0);
assert.ok(second.precpu_stats.system_cpu_usage > 0);
assert.ok(second.cpu_stats.system_cpu_usage > second.precpu_stats.system_cpu_usage);
assert.equal(second.memory_stats.usage, 52428800);

const exported = scratch + "/running.tar";
await cli("export", "-o", exported, running);
assert.ok((await tarList(exported)).includes("etc/alpine-release"));
assert.equal((await execute("/usr/bin/tar", ["-xOf", exported, "etc/alpine-release"])).stdout, "3.22.0\n");

const streamed = await cliBuffer("export", stopped);
assert.ok(Buffer.isBuffer(streamed.stdout) && streamed.stdout.length > 0);
assert.deepEqual(streamed.stdout, readFileSync(exported), "stdout export must match the file export");

await assert.rejects(cli("container", "export", "stats-export-client-missing"), error => {
  assert.equal(error.code, 1);
  assert.match(error.stderr, /No such container/);
  return true;
});
console.log("stats-export-client-ok");

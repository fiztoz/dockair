// Real Docker CLI against an explicitly supplied, private fixture socket only.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { request } from "node:http";
import { promisify } from "node:util";

assert.equal(process.versions.bun, undefined, "Use Node.js 26");
assert.equal(process.versions.node.split(".")[0], "26", "Use Node.js 26");
const [socket, target, kept, running, docker] = process.argv.slice(2);
assert.ok(socket?.startsWith("/") && target && kept && running && docker,
  "expected private socket, three IDs and Docker executable");
const execute = promisify(execFile);
const cli = (...args) => execute(docker, ["--host", "unix://" + socket, ...args], {
  timeout: 5000, maxBuffer: 1024 * 1024,
});
function http(method, path) {
  return new Promise((resolve, reject) => {
    const req = request({ socketPath: socket, method, path }, response => {
      const chunks = [];
      response.on("data", chunk => chunks.push(Buffer.from(chunk)));
      response.on("error", reject);
      response.on("end", () => {
        try {
          resolve({ status: response.statusCode, body: JSON.parse(Buffer.concat(chunks).toString("utf8")) });
        } catch (error) { reject(error); }
      });
    });
    req.setTimeout(5000, () => req.destroy(new Error("fixture request timed out")));
    req.on("error", reject);
    req.end();
  });
}
const inspect = id => http("GET", `/v1.45/containers/${id}/json`);
const filters = { label: ["scope=prune-client", "disposable=yes"], "label!": ["protected"] };
const prunePath = value => "/v1.45/containers/prune?filters=" + encodeURIComponent(JSON.stringify(value));
assert.equal((await inspect(target)).status, 200);
assert.equal((await http("POST", prunePath({ ...filters, until: ["24h"] }))).status, 501);
await assert.rejects(cli("container", "prune", "--force", "--filter", "until=24h"), error => {
  assert.equal(error.code, 1);
  assert.match(error.stderr, /filter until/);
  return true;
});
assert.equal((await inspect(target)).status, 200, "unsupported filters must not delete any candidate");
const result = await cli("container", "prune", "--force",
  "--filter", "label=scope=prune-client", "--filter", "label=disposable=yes", "--filter", "label!=protected");
assert.ok(result.stdout.includes(target));
assert.ok(!result.stdout.includes(kept) && !result.stdout.includes(running));
assert.equal((await inspect(target)).status, 404);
assert.equal((await inspect(kept)).status, 200);
assert.equal((await inspect(running)).body.State.Running, true);
assert.deepEqual(await http("POST", prunePath(filters)), {
  status: 200, body: { ContainersDeleted: [], SpaceReclaimed: 0 },
});
console.log("container-prune-client-ok");

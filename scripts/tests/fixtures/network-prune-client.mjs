// Real Docker CLI against an explicitly supplied, private fixture socket only.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { request } from "node:http";
import { promisify } from "node:util";

assert.equal(process.versions.bun, undefined, "Use Node.js 26");
assert.equal(process.versions.node.split(".")[0], "26", "Use Node.js 26");
const [socket, target, protectedNetwork, other, used, recent, docker] = process.argv.slice(2);
assert.ok(socket?.startsWith("/") && target && protectedNetwork && other && used && recent && docker,
  "expected private socket, five network names and Docker executable");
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
const status = async name => (await http("GET", `/v1.45/networks/${encodeURIComponent(name)}`)).status;
const present = async () => Promise.all([target, protectedNetwork, other, used, recent].map(status));
const prunePath = value => "/v1.45/networks/prune?filters=" + encodeURIComponent(JSON.stringify(value));
assert.deepEqual(await present(), [200, 200, 200, 200, 200]);

assert.equal((await http("POST", prunePath({ dangling: ["true"] }))).status, 501);
await assert.rejects(cli("network", "prune", "--force", "--filter", "dangling=true"), error => {
  assert.equal(error.code, 1);
  assert.match(error.stderr, /filter dangling/);
  return true;
});
assert.deepEqual(await present(), [200, 200, 200, 200, 200],
  "unsupported filters must not delete any candidate");

const labeled = await cli("network", "prune", "--force",
  "--filter", "label=scope=network-prune-client", "--filter", "label!=protected",
  "--filter", "until=2000-06-01T00:00:00Z");
assert.ok(labeled.stdout.includes(target));
for (const name of [protectedNetwork, other, used, recent]) assert.ok(!labeled.stdout.includes(name));
assert.deepEqual(await present(), [404, 200, 200, 200, 200]);

const dated = await cli("network", "prune", "--force", "--filter", "until=2000-06-01T00:00:00Z");
for (const name of [protectedNetwork, other]) assert.ok(dated.stdout.includes(name));
for (const name of [target, used, recent]) assert.ok(!dated.stdout.includes(name));
assert.deepEqual(await present(), [404, 404, 404, 200, 200]);
assert.deepEqual(await http("POST", prunePath({ until: ["2000-06-01T00:00:00Z"] })), {
  status: 200, body: { NetworksDeleted: [] },
});
console.log("network-prune-client-ok");

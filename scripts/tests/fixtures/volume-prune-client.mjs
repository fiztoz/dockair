// Real Docker CLI against an explicitly supplied, private fixture socket only.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { request } from "node:http";
import { promisify } from "node:util";

assert.equal(process.versions.bun, undefined, "Use Node.js 26");
assert.equal(process.versions.node.split(".")[0], "26", "Use Node.js 26");
const [socket, orphan, usedAnonymous, target, protectedVolume, other, used, docker] = process.argv.slice(2);
assert.ok(socket?.startsWith("/") && orphan && usedAnonymous && target && protectedVolume && other && used && docker,
  "expected private socket, six volume names and Docker executable");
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
const status = async name => (await http("GET", `/v1.45/volumes/${encodeURIComponent(name)}`)).status;
const present = async (...names) => Promise.all(names.map(status));
const filters = { label: ["scope=volume-prune-client"], "label!": ["protected"], all: ["true"] };
const prunePath = value => "/v1.45/volumes/prune?filters=" + encodeURIComponent(JSON.stringify(value));
assert.deepEqual(await present(orphan, usedAnonymous, target, protectedVolume, other, used), [200, 200, 200, 200, 200, 200]);

assert.equal((await http("POST", prunePath({ ...filters, until: ["1h"] }))).status, 501);
await assert.rejects(cli("volume", "prune", "--force", "--filter", "until=1h"), error => {
  assert.equal(error.code, 1);
  assert.match(error.stderr, /filter until/);
  return true;
});
assert.deepEqual(await present(orphan, usedAnonymous, target, protectedVolume, other, used), [200, 200, 200, 200, 200, 200],
  "unsupported filters must not delete any candidate");

const anonymous = await cli("volume", "prune", "--force");
assert.ok(anonymous.stdout.includes(orphan));
for (const name of [usedAnonymous, target, protectedVolume, other, used]) assert.ok(!anonymous.stdout.includes(name));
assert.deepEqual(await present(orphan, usedAnonymous, target, protectedVolume, other, used), [404, 200, 200, 200, 200, 200]);

const labeled = await cli("volume", "prune", "--force", "--all",
  "--filter", "label=scope=volume-prune-client", "--filter", "label!=protected");
assert.ok(labeled.stdout.includes(target));
for (const name of [usedAnonymous, protectedVolume, other, used]) assert.ok(!labeled.stdout.includes(name));
assert.deepEqual(await present(orphan, usedAnonymous, target, protectedVolume, other, used), [404, 200, 404, 200, 200, 200]);
assert.deepEqual(await http("POST", prunePath(filters)), {
  status: 200, body: { VolumesDeleted: [], SpaceReclaimed: 0 },
});
// Replay the three successful calls (two deletions plus the no-op), but not the rejected requests.
const replay = await cli("events", "--since", "1", "--until", String((Date.now() + 1000) / 1000),
  "--filter", "type=volume", "--filter", "event=destroy", "--filter", "event=prune", "--format", "{{json .}}");
const events = replay.stdout.trim().split("\n").filter(Boolean).map(line => JSON.parse(line));
assert.deepEqual(events.map(e => [e.Action, e.Actor.ID]), [
  ["destroy", orphan], ["prune", ""], ["destroy", target], ["prune", ""], ["prune", ""],
]);
for (const e of events.filter(e => e.Action === "destroy")) assert.deepEqual(e.Actor.Attributes, { driver: "local" });
for (const e of events.filter(e => e.Action === "prune")) assert.match(e.Actor.Attributes.reclaimed, /^\d+$/);
assert.equal(events.at(-1).Actor.Attributes.reclaimed, "0");
console.log("volume-prune-client-ok");

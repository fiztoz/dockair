// Real Docker CLI against an explicitly supplied, private fixture socket only.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { request } from "node:http";
import { promisify } from "node:util";

assert.equal(process.versions.bun, undefined, "Use Node.js 26");
assert.equal(process.versions.node.split(".")[0], "26", "Use Node.js 26");
const [socket, dangling, redis, target, protectedImage, recent, infrastructure, used, alpine, docker] =
  process.argv.slice(2);
assert.ok(socket?.startsWith("/") && dangling && redis && target && protectedImage && recent
  && infrastructure && used && alpine && docker,
  "expected private socket, eight image references and Docker executable");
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
// Docker shows Docker Hub names without the default registry and library prefix.
const familiar = name => name.replace(/^docker\.io\/(library\/)?/, "");
const redisDigest = redis.slice(redis.indexOf("@") + 1);
const all = [dangling, redis, target, protectedImage, recent, infrastructure, used, alpine];
const present = async () => {
  const { status, body } = await http("GET", "/v1.45/images/json");
  assert.equal(status, 200);
  // Digest-only and ID-named images appear in RepoDigests or only as Id, as in Docker.
  const names = new Set(body.flatMap(image => [...image.RepoTags, ...image.RepoDigests, image.Id]));
  return all.map(name => names.has(familiar(name)));
};
const prunePath = value => "/v1.45/images/prune?filters=" + encodeURIComponent(JSON.stringify(value));
const scoped = {
  label: ["scope=image-prune-client"], "label!": ["protected"], until: ["2000-06-01T00:00:00Z"],
};
assert.deepEqual(await present(), [true, true, true, true, true, true, true, true]);

// Unsupported filters fail before any untag or garbage collection.
const unsupported = await http("POST", prunePath({ reference: ["x"] }));
assert.equal(unsupported.status, 501);
assert.match(unsupported.body.message, /filter reference/);
await assert.rejects(cli("image", "prune", "--force", "--filter", "reference=x"), error => {
  assert.equal(error.code, 1);
  assert.match(error.stderr, /filter reference/);
  return true;
});
assert.deepEqual(await present(), [true, true, true, true, true, true, true, true],
  "unsupported filters must not delete any candidate");

// Store-wide garbage collection is reported even when no image matches.
assert.deepEqual(await http("POST", prunePath({ dangling: ["true"], label: ["scope=image-prune-client"] })), {
  status: 200, body: { ImagesDeleted: [], SpaceReclaimed: 4096 },
});
assert.deepEqual(await present(), [true, true, true, true, true, true, true, true]);

// The CLI sends dangling=true by default.
const pruned = await cli("image", "prune", "--force");
for (const line of [`untagged: ${dangling}`, `deleted: ${dangling}`, `untagged: ${familiar(redis)}`, `deleted: ${redisDigest}`])
  assert.ok(pruned.stdout.includes(line), line);
assert.match(pruned.stdout, /Total reclaimed space: /);
for (const name of [target, protectedImage, recent, infrastructure, used, alpine])
  assert.ok(!pruned.stdout.includes(name));
assert.deepEqual(await present(), [false, false, true, true, true, true, true, true]);

// The CLI sends dangling=false for --all, plus the label and until filters.
const labeled = await cli("image", "prune", "--force", "--all",
  "--filter", "label=scope=image-prune-client", "--filter", "label!=protected",
  "--filter", "until=2000-06-01T00:00:00Z");
for (const line of [`untagged: ${target}`, "deleted: sha256:" + "1".repeat(64)])
  assert.ok(labeled.stdout.includes(line), line);
for (const name of [protectedImage, recent, infrastructure, used, alpine])
  assert.ok(!labeled.stdout.includes(name));
assert.match(labeled.stdout, /Total reclaimed space: /);
assert.deepEqual(await present(), [false, false, false, true, true, true, true, true]);

assert.deepEqual(await http("POST", prunePath({ dangling: ["false"], ...scoped })), {
  status: 200, body: { ImagesDeleted: [], SpaceReclaimed: 0 },
});
assert.deepEqual(await present(), [false, false, false, true, true, true, true, true]);
console.log("image-prune-client-ok");

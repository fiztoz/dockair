// Docker is always directed to the private socket supplied by the Swift fixture.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { request } from "node:http";
import { promisify } from "node:util";

const [socket, docker, id, tag1, tag2, digest] = process.argv.slice(2);
assert.ok(socket?.startsWith("/") && docker?.startsWith("/") && id && tag1 && tag2 && digest);
// Docker shows Docker Hub names without the default registry and library prefix.
const familiar = (name: string) => name.replace(/^docker\.io\/(library\/)?/, "");
const cli = (...args: string[]) => promisify(execFile)(docker, ["--host", "unix://" + socket, ...args], {
  timeout: 5000, maxBuffer: 1024 * 1024,
});
const response = await new Promise<{ status: number | undefined; body: any[] }>((resolve, reject) => {
  const req = request({ socketPath: socket, method: "GET", path: "/v1.45/images/json" }, res => {
    const chunks: Buffer[] = [];
    res.on("data", chunk => chunks.push(Buffer.from(chunk)));
    res.on("error", reject);
    res.on("end", () => {
      try { resolve({ status: res.statusCode, body: JSON.parse(Buffer.concat(chunks).toString()) }); }
      catch (error) { reject(error); }
    });
  });
  req.setTimeout(5000, () => req.destroy(new Error("fixture request timed out")));
  req.on("error", reject);
  req.end();
});
assert.equal(response.status, 200);
const matches = response.body.filter(image => image.Id === id);
assert.equal(matches.length, 1);
assert.deepEqual(matches[0].RepoTags, [tag1, tag2].map(familiar));
assert.deepEqual(matches[0].RepoDigests, [familiar(digest)]);
const lines = (stdout: string) => stdout.trim().split(/\r?\n/).filter(Boolean).sort();
const format = "{{.Repository}}:{{.Tag}} {{.ID}}";
const defaults = await cli("images", "--no-trunc", "--format", format);
assert.deepEqual(lines(defaults.stdout), [`alpine:one ${id}`, `alpine:two ${id}`]);
const filtered = await cli("images", "--no-trunc", "--filter", "reference=" + tag1, "--format", format);
assert.deepEqual(lines(filtered.stdout), [`alpine:one ${id}`]);
const either = await cli("images", "--no-trunc", "--filter", "reference=" + tag1, "--filter", "reference=" + tag2, "--format", format);
assert.deepEqual(lines(either.stdout), [`alpine:one ${id}`, `alpine:two ${id}`]);
const dangling = await cli("images", "--filter", "dangling=true", "--format", "{{.ID}}");
assert.deepEqual(lines(dangling.stdout), []);
console.log("image-list-client-ok");

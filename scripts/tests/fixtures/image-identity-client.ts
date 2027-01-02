// All Docker commands target the private gateway socket; no host daemon is used.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { promisify } from "node:util";

const [socket, docker, id, tag1, tag2, digest] = process.argv.slice(2);
assert.ok(socket?.startsWith("/") && docker?.startsWith("/") && id && tag1 && tag2 && digest);
// Docker shows Docker Hub names without the default registry and library prefix.
const familiar = (name: string) => name.replace(/^docker\.io\/(library\/)?/, "");
const cli = (...args: string[]) => promisify(execFile)(docker, ["--host", "unix://" + socket, ...args], {
  timeout: 5000, maxBuffer: 1024 * 1024,
});
const info = await cli("info", "--format", "{{.Images}}");
assert.equal(info.stdout.trim(), "1");
const list = await cli("images", "--no-trunc", "--format", "{{.ID}}");
assert.ok(list.stdout.trim().split(/\r?\n/).every(line => line === id));
for (const reference of [tag1, digest, id, id.slice(7, 19)]) {
  const result = await cli("image", "inspect", reference);
  const images = JSON.parse(result.stdout);
  assert.equal(images.length, 1);
  assert.equal(images[0].Id, id);
  assert.deepEqual(images[0].RepoTags, [tag1, tag2].map(familiar));
  assert.deepEqual(images[0].RepoDigests, [familiar(digest)]);
}
console.log("image-identity-client-ok");

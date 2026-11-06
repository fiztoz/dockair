// Real Docker CLI against an explicitly supplied, private fixture socket only.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { promisify } from "node:util";

assert.equal(process.versions.bun, undefined, "Use Node.js 26");
assert.equal(process.versions.node.split(".")[0], "26", "Use Node.js 26");
const [socket, out, ...rest] = process.argv.slice(2);
const docker = rest.pop();
const [tagged, repository, encoded, identifier, missing] = rest;
assert.ok(socket?.startsWith("/") && out && docker && missing,
  "expected private socket, output directory, five selectors and Docker executable");
const execute = promisify(execFile);
const cli = (...args) => execute(docker, ["--host", "unix://" + socket, ...args], {
  timeout: 15000, maxBuffer: 1024 * 1024,
});
const failure = async (expected, ...args) => {
  const error = await cli(...args).then(() => assert.fail("docker " + args.join(" ") + " must fail"), e => e);
  assert.equal(error.code, 1);
  assert.match(error.stderr, expected);
};

// Each successful save streams the staged fixture archive verbatim into the
// -o file; the Swift test compares those bytes and the resolved references.
await cli("save", "-o", out + "/tag.tar", tagged);
await cli("save", "-o", out + "/repo.tar", repository);
await cli("save", "-o", out + "/encoded.tar", encoded);
await cli("save", "-o", out + "/id.tar", identifier);
await cli("save", "-o", out + "/multi.tar", repository, encoded);

await failure(/No such image/, "save", "-o", out + "/missing.tar", missing);
// --platform needs Docker API 1.48; the CLI refuses before sending or the
// daemon rejects the option. Either way nothing is saved.
await failure(/platform/i, "save", "--platform", "linux/amd64", tagged);
console.log("image-save-client-ok");

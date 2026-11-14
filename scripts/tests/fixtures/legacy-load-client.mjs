// Real Docker CLI against an explicitly supplied, private fixture socket only.
import assert from "node:assert/strict";
import { execFile, spawn } from "node:child_process";
import { closeSync, openSync } from "node:fs";
import { promisify } from "node:util";

assert.equal(process.versions.bun, undefined, "Use Node.js 26");
assert.equal(process.versions.node.split(".")[0], "26", "Use Node.js 26");
const [socket, docker, classic, untagged, escaping, mismatched] = process.argv.slice(2);
assert.ok([socket, docker, classic, untagged, escaping, mismatched].every(value => value?.startsWith("/")),
  "expected the private socket, the Docker executable and four absolute archive paths");
const base = ["--host", "unix://" + socket];
const execute = promisify(execFile);
const cli = (...args) => execute(docker, [...base, ...args], { timeout: 15000, maxBuffer: 1024 * 1024 });
const failure = async (expected, ...args) => {
  const error = await cli(...args).then(() => assert.fail("docker " + args.join(" ") + " must fail"), e => e);
  assert.equal(error.code, 1);
  assert.match(error.stderr, expected);
};

// The first load is the one the Swift test unpacks: two images, three tags, one layer saved as a symlink.
const loaded = await cli("load", "--input", classic);
assert.equal(loaded.stdout.split("\n").filter(line => line.startsWith("Loaded image: ")).join("\n"), [
  "Loaded image: example.com/legacy:v1", "Loaded image: example.com/legacy:stable", "Loaded image: example.com/legacy-b:v1",
].join("\n"));
assert.doesNotMatch(loaded.stdout, /Loaded image ID/);

const quiet = await cli("load", "--quiet", "--input", classic);
assert.match(quiet.stdout, /Loaded image: example\.com\/legacy:v1\n/);
assert.doesNotMatch(quiet.stdout, /Loading image archive/);

// `docker load < archive` reads the upload from standard input.
const input = openSync(classic, "r");
const piped = spawn(docker, [...base, "load"], { stdio: [input, "pipe", "pipe"] });
let stdout = "";
let stderr = "";
piped.stdout.on("data", chunk => { stdout += chunk; });
piped.stderr.on("data", chunk => { stderr += chunk; });
const code = await new Promise(resolve => piped.on("close", resolve));
closeSync(input);
assert.equal(code, 0, stderr);
assert.match(stdout, /Loaded image: example\.com\/legacy-b:v1\n/);

// An image without tags is reported by its ID.
const bare = await cli("load", "--input", untagged);
assert.match(bare.stdout, /Loaded image ID: sha256:[0-9a-f]{64}\n$/);

await failure(/points outside the archive/, "load", "--input", escaping);
await failure(/invalid diffID for layer 0/, "load", "--input", mismatched);
console.log("legacy-load-client-ok");

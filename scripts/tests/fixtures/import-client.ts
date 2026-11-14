// All Docker commands target the private gateway socket; no host daemon is used.
import assert from "node:assert/strict";
import { execFile, spawn } from "node:child_process";
import { closeSync, openSync } from "node:fs";
import { promisify } from "node:util";

const [socket, docker, tarball, gzipped] = process.argv.slice(2);
assert.ok(socket?.startsWith("/") && docker?.startsWith("/") && tarball?.startsWith("/") && gzipped?.startsWith("/"));
const base = ["--host", "unix://" + socket];
const cli = (...args: string[]) => promisify(execFile)(docker, [...base, ...args], {
  timeout: 15000, maxBuffer: 1024 * 1024,
});
const failure = async (expected: RegExp, ...args: string[]) => {
  const error: any = await cli(...args).then(() => assert.fail("docker " + args.join(" ") + " must fail"), e => e);
  assert.equal(error.code, 1);
  assert.match(error.stderr, expected);
};

// The first import is the one the Swift test unpacks: the CLI sends repo, message and every --change.
const tagged = await cli(
  "import", "--change", 'CMD ["serve"]', "--change", "ENV MODE=prod", "--change", "EXPOSE 8080",
  "--message", "snapshot", tarball, "example.com/imported:v1");
assert.match(tagged.stdout, /^sha256:\S+\n$/);

// `docker import -` reads the archive from standard input.
const input = openSync(tarball, "r");
const stdin = spawn(docker, [...base, "import", "-", "example.com/streamed:v1"], {
  stdio: [input, "pipe", "pipe"],
});
let stdout = "";
let stderr = "";
stdin.stdout.on("data", chunk => { stdout += chunk; });
stdin.stderr.on("data", chunk => { stderr += chunk; });
const code = await new Promise(resolve => stdin.on("close", resolve));
closeSync(input);
assert.equal(code, 0, stderr);
assert.match(stdout, /^sha256:\S+\n$/);

// Untagged and gzip-compressed, then with --platform.
const untagged = await cli("import", gzipped);
assert.match(untagged.stdout, /^sha256:\S+\n$/);
const platform = await cli("import", "--platform", "linux/amd64", tarball, "example.com/amd:v1");
assert.match(platform.stdout, /^sha256:\S+\n$/);

await failure(/does not support image import from a URL/, "import", "http://example.com/rootfs.tar", "x:v1");
await failure(/RUN is not a valid change command/, "import", "--change", "RUN echo x", tarball, "x:v1");
await failure(/operating system is not supported/, "import", "--platform", "windows/amd64", tarball, "x:v1");
await failure(/truncated tar archive|invalid tar checksum/, "import", "/etc/hosts", "x:v1");
console.log("import-client-ok");

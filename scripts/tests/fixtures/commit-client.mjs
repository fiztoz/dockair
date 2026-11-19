// Real Docker CLI against an explicitly supplied, private fixture socket only.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { promisify } from "node:util";

assert.equal(process.versions.bun, undefined, "Use Node.js 26");
assert.equal(process.versions.node.split(".")[0], "26", "Use Node.js 26");
const [socket, source, docker] = process.argv.slice(2);
assert.ok(socket?.startsWith("/") && source && docker,
  "expected private socket, source container name and Docker executable");
const execute = promisify(execFile);
const cli = (...args) => execute(docker, ["--host", "unix://" + socket, ...args], {
  timeout: 15000, maxBuffer: 1024 * 1024,
});
const failure = async (expected, ...args) => {
  const error = await cli(...args).then(() => assert.fail("docker " + args.join(" ") + " must fail"), e => e);
  assert.equal(error.code, 1);
  assert.match(error.stderr, expected);
};

// The first successful commit is the one the Swift test unpacks and inspects.
const committed = await cli(
  "commit", "--change", 'CMD ["serve"]', "--change", "ENV MODE=prod", "--change", "EXPOSE 8080",
  "--change", 'ONBUILD RUN ["echo", "hello world"]',
  "--change", "ONBUILD COPY --from=builder /src /dst",
  "-m", "snapshot", "-a", "Dev", source, "committed:v1");
assert.ok(committed.stdout.startsWith("sha256:"), committed.stdout);

await failure(/not a valid change command/, "commit", "--change", "RUN echo x", source, "bad:v1");
await failure(/ONBUILD/i, "commit", "--change", "ONBUILD FROM alpine", source, "bad:v1");
await failure(/No such container/, "commit", "missing-container", "x:v1");

const unpaused = await cli("commit", "-p=false", source, "plain");
// The CLI prints a deprecation warning for --pause before the image ID.
assert.match(unpaused.stdout, /^sha256:\S+$/m);
await cli("export", source);
const events = await cli("events", "--since", "1", "--until", new Date(Date.now() + 200).toISOString(),
  "--filter", "image=alpine", "--filter", "event=commit", "--filter", "event=export", "--format", "{{json .}}");
const rows = events.stdout.trim().split("\n").filter(Boolean).map(line => JSON.parse(line));
assert.deepEqual(rows.map(e => [e.Action, e.Actor.Attributes.name, e.Actor.Attributes.team, e.Actor.Attributes.image]),
  ["commit", "commit", "export"].map(action => [action, source, "blue", "alpine:3.22"]));
assert.deepEqual(rows.slice(0, 2).map(e => e.Actor.Attributes.imageRef), ["committed:v1", "plain:latest"]);
assert.equal(rows[0].Actor.Attributes.imageID, committed.stdout.trim());
assert.equal(rows[0].Actor.Attributes.comment, "snapshot");
console.log("commit-client-ok");

import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdir, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { promisify } from "node:util";
import { assertDockairStatus, validateVerifyRoot } from "../compose-watch/verify-lib.mjs";

const fixture = validateVerifyRoot(process.env, "compose-sibling-build");
await assertDockairStatus(fixture);
const [binary] = process.argv.slice(2);
const exec = promisify(execFile);
const project = "siblings-" + randomUUID().slice(0, 12);
const owner = "com.dockair.tests.sibling.owner";
const child = "dockair.invalid/" + project + ":app";
const producer = "dockair.invalid/" + project + ":producer";
const probe = project + "-probe";
const file = join(fixture.root, "compose.json");
const assets = join(fixture.root, "producer");
const application = join(fixture.root, "child");
const docker = async (...args) => (await exec("docker", args, { timeout: 60_000 })).stdout;
const compose = (...args) => exec(binary, ["compose", "--socket", fixture.socket, "-p", project, "-f", file, ...args],
  { timeout: 150_000, env: { ...process.env, BUILDKIT_PROGRESS: "plain" } });
const owned = async type => {
  const args = type === "images" ? ["image", "ls", "-aq", "--no-trunc"] : ["ps", "-aq", "--no-trunc"];
  return (await docker(...args, "--filter", "label=" + owner + "=" + project)).trim().split(/\s+/u).filter(Boolean);
};
for (const directory of [assets, application]) await mkdir(directory);
// The input contexts are separate. Only the producer has the revision file.
await writeFile(join(assets, "nonce"), randomUUID());
await writeFile(join(assets, "Dockerfile"), [
  "FROM alpine:3.22",
  "LABEL " + owner + "=" + project,
  "COPY nonce /test-nonce",
  "RUN cat /proc/sys/kernel/random/uuid > /cache-stamp",
  "COPY revision /producer-revision",
].join("\n") + "\n");
await writeFile(join(application, "Dockerfile"), [
  "FROM siblinginput",
  'ENTRYPOINT ["/bin/cat"]',
  'CMD ["/cache-stamp", "/producer-revision"]',
].join("\n") + "\n");
await writeFile(file, JSON.stringify({ services: {
  assets: { image: producer, profiles: ["build-inputs"], network_mode: "none",
    build: { context: "./producer", network: "none", provenance: false } },
  app: { image: child, network_mode: "service:db",
    build: { context: "./child", network: "none", provenance: false, additional_contexts: { siblinginput: "service:assets" } } },
  db: { image: "dockair.invalid/" + project + ":unused-db" },
} }));

async function buildRevision(revision, services) {
  await writeFile(join(assets, "revision"), revision + "\n");
  await compose("build", ...services);
  assert.deepEqual(await owned("containers"), [], "a build must leave the services unstarted");
  assert.equal((await docker("ps", "-aq", "--filter", "label=com.dockair.compose.project=" + project)).trim(), "");
  const [image, input] = JSON.parse(await docker("image", "inspect", child, producer));
  assert.equal(image.Config.Labels[owner], project);
  assert.equal(input.Config.Labels[owner], project);
  const bytes = await docker("run", "--rm", "--pull", "never", "--network", "none", "--name", probe,
    "--label", owner + "=" + project, child);
  const [stamp, actual, trailing] = bytes.split("\n");
  assert.match(stamp, /^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$/u);
  assert.equal(actual, revision);
  assert.equal(trailing, "");
  assert.equal(bytes, stamp + "\n" + revision + "\n");
  return { image: image.Id, producer: input.Id, stamp, revision };
}

assert.deepEqual(await owned("images"), []);
assert.deepEqual(await owned("containers"), []);
for (const tag of [child, producer]) {
  await assert.rejects(docker("image", "inspect", tag), error => /no such image/iu.test(error.stderr));
}
try {
  const first = await buildRevision(randomUUID(), ["app"]);
  const second = await buildRevision(randomUUID(), []);
  assert.equal(second.stamp, first.stamp, "the original RUN must come from the warm builder cache");
  assert.notEqual(second.producer, first.producer);
  assert.notEqual(second.image, first.image);
  console.log("compose-sibling-build-ok", JSON.stringify({ first, second }));
} finally {
  for (const id of await owned("containers")) {
    const [record] = JSON.parse(await docker("inspect", id));
    assert.equal(record.Name, "/" + probe);
    assert.equal(record.Config.Labels[owner], project);
    await docker("rm", "-f", "-v", id);
  }
  for (const id of new Set(await owned("images"))) {
    const [image] = JSON.parse(await docker("image", "inspect", id));
    assert.equal(image.Config.Labels[owner], project);
    const tags = (image.RepoTags ?? []).filter(tag => tag !== "<none>:<none>");
    assert.ok(tags.every(tag => tag === child || tag === producer), "unexpected alias for fixture image " + id);
    await docker("image", "rm", ...(tags.length ? tags : [id]));
  }
  assert.deepEqual(await owned("images"), []);
}

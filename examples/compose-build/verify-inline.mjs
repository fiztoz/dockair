import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdir, readdir, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { promisify } from "node:util";
import { assertDockairStatus, validateVerifyRoot } from "../compose-watch/verify-lib.mjs";

const fixture = validateVerifyRoot(process.env, "compose-inline");
await assertDockairStatus(fixture);
const [binary] = process.argv.slice(2);
const exec = promisify(execFile);
const project = "inline-" + randomUUID().slice(0, 12);
const tag = "dockair.invalid/" + project + ":dev";
const owner = "com.dockair.tests.inline.owner";
const context = join(fixture.root, "source with spaces");
const file = join(fixture.root, "compose.json");
const docker = async (...args) => (await exec("docker", args, {timeout: 60_000})).stdout;
const compose = (...args) => exec(binary, ["compose", "--socket", fixture.socket, "-f", file, "-p", project, ...args],
  {timeout: 120_000, env: {...process.env, INLINE_TEST_VALUE: "compose-value"}});
const initial = randomUUID();
const next = randomUUID();
const payload = randomUUID() + "\n";
const literal = "  café ${PRESERVED} $HOME compose-value  ";
const files = [".dockerignore", "payload", "private.ignored"];
await mkdir(context);
await writeFile(join(context, "payload"), payload);
await writeFile(join(context, "private.ignored"), "must stay outside the build context");
await writeFile(join(context, ".dockerignore"), "private.ignored\n");

// Compose v5.8's internal/e2e/fixtures/watch/rebuild.yaml uses dockerfile_inline plus COPY from the checkout.
async function model(revision, ignored = false) {
  const recipe = [
    "FROM alpine:3.22", 'LABEL ' + owner + '="' + project + '"',
    "COPY " + (ignored ? "private.ignored" : "payload") + " /payload",
    "COPY <<'PROOF' /inline", "  café $${PRESERVED} $$HOME ${INLINE_TEST_VALUE}  ", revision, "PROOF",
    'CMD ["sleep", "1800"]',
  ].join("\n");
  await writeFile(file, JSON.stringify({services: {app: {
    image: tag, platform: "linux/arm64", network_mode: "none", mem_limit: "256m", pull_policy: "never",
    build: {context, dockerfile_inline: recipe, network: "none", provenance: false},
  }}}));
}

async function proof(revision) {
  const [guest] = JSON.parse(await docker("inspect", project + "-app-1"));
  assert.equal(guest.Config.Labels["com.dockair.compose.project"], project);
  assert.equal(guest.Config.Labels["com.dockair.compose.service"], "app");
  assert.ok(guest.State.Running);
  const [image] = JSON.parse(await docker("image", "inspect", tag));
  assert.equal(image.Config.Labels[owner], project);
  assert.equal(await docker("exec", guest.Id, "cat", "/inline"), literal + "\n" + revision + "\n");
  assert.equal(await docker("exec", guest.Id, "cat", "/payload"), payload);
  const boot = (await docker("exec", guest.Id, "cat", "/proc/sys/kernel/random/boot_id")).trim();
  assert.match(boot, /^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$/);
  assert.deepEqual((await readdir(context)).sort(), files);
  return {id: guest.Id, image: image.Id, boot};
}

const ids = async () => (await docker("image", "ls", "-aq", "--no-trunc", "--filter", "label=" + owner + "=" + project))
  .trim().split(/\s+/).filter(Boolean);
assert.deepEqual(await ids(), []);
await model(initial);
try {
  await compose("build", "app");
  assert.equal((await docker("ps", "-aq", "--filter", "label=com.dockair.compose.project=" + project)).trim(), "");
  await compose("up", "-d", "--no-build");
  const before = await proof(initial);
  await model(initial, true);
  await assert.rejects(compose("up", "-d", "--build"), error => (error.stderr + error.stdout).includes("private.ignored"));
  assert.deepEqual(await proof(initial), before);
  await model(next);
  await compose("up", "-d", "--build");
  const after = await proof(next);
  for (const key of ["id", "image", "boot"]) assert.notEqual(before[key], after[key]);
  console.log("compose-inline-ok", JSON.stringify({before, after}));
} finally {
  await model(initial);
  try {
    await compose("down", "--volumes");
  } finally {
    for (const id of new Set(await ids())) {
      const [image] = JSON.parse(await docker("image", "inspect", id));
      assert.equal(image.Config.Labels[owner], project);
      const tags = (image.RepoTags ?? []).filter(t => t !== "<none>:<none>");
      assert.ok(tags.every(t => t === tag), "unexpected alias to fixture image " + id);
      await docker("image", "rm", tags.length ? tag : id);
    }
    assert.deepEqual(await ids(), []);
  }
}

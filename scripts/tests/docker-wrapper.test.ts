import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { chmod, mkdtemp, readFile, rm, stat, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { node, test, type TestContext } from "./test-harness.ts";

const execute = promisify(execFile);
const generator = fileURLToPath(new URL("../make-docker-wrapper.mjs", import.meta.url));

async function fixture(t: TestContext) {
  const directory = await mkdtemp(join(tmpdir(), "dockair-wrapper-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const binary = join(directory, "docker 'fixture'");
  await writeFile(binary, `#!${node}
console.log(JSON.stringify({
  args: process.argv.slice(2),
  host: process.env.DOCKER_HOST,
  context: process.env.DOCKER_CONTEXT ?? null,
}));
process.exitCode = Number(process.env.FIXTURE_EXIT ?? 0);
`);
  await chmod(binary, 0o700);
  const socket = join(directory, "a 'quoted' socket.sock");
  const output = join(directory, "nested", "docker 'wrapper'");
  const env = { ...process.env, DOCKAIR_DOCKER_BIN: binary };
  const generate = (args: string[] = [], extra: NodeJS.ProcessEnv = {}) => execute(node,
    [generator, "--socket", socket, "--output", output, ...args],
    { env: { ...env, ...extra }, timeout: 5000 });
  return { directory, binary, socket, output, env, generate };
}

test("generated client pins the selected endpoint and safely quotes paths and arguments", async t => {
  const f = await fixture(t);
  const generated = await f.generate();
  assert.ok(generated.stdout.includes('"dev.containers.dockerPath"'));
  assert.ok(generated.stdout.includes(f.output));
  assert.equal((await stat(f.output)).mode & 0o777, 0o700);
  await execute("/bin/sh", ["-n", f.output]);
  const args = ["version", "--format", "literal 'quotes' $HOME $(false)"];
  const result = await execute(f.output, args, {
    env: { ...f.env, PATH: dirname(f.output), DOCKER_HOST: "tcp://unselected.invalid:2375", DOCKER_CONTEXT: "unselected" },
    timeout: 5000,
  });
  assert.deepEqual(JSON.parse(result.stdout), { args, host: "unix://" + f.socket, context: null });
  assert.equal(result.stderr, "");
});

test("generated client preserves a delegated failure and its output", async t => {
  const f = await fixture(t);
  await f.generate();
  await assert.rejects(execute(f.output, ["version"], {
    env: { ...f.env, FIXTURE_EXIT: "7" }, timeout: 5000,
  }), error => {
    assert.equal(error.code, 7);
    assert.deepEqual(JSON.parse(error.stdout).args, ["version"]);
    assert.equal(error.stderr, "");
    return true;
  });
});

test("generator refuses to overwrite an unrelated file", async t => {
  const f = await fixture(t);
  const unrelated = join(f.directory, "unrelated");
  await writeFile(unrelated, "keep this file unchanged\n", { mode: 0o600 });
  await assert.rejects(f.generate(["--output", unrelated]), error => {
    assert.match(error.stderr, /refusing to overwrite an unrelated file/);
    return true;
  });
  assert.equal(await readFile(unrelated, "utf8"), "keep this file unchanged\n");
  assert.equal((await stat(unrelated)).mode & 0o777, 0o600);
});

test("generator can refresh its own wrapper and restores private executable permissions", async t => {
  const f = await fixture(t);
  await f.generate();
  await chmod(f.output, 0o644);
  const socket = join(f.directory, "replacement.sock");
  await f.generate(["--socket", socket]);
  assert.equal((await stat(f.output)).mode & 0o777, 0o700);
  const result = await execute(f.output, ["version"], { env: f.env, timeout: 5000 });
  assert.equal(JSON.parse(result.stdout).host, "unix://" + socket);
});

test("invalid generator arguments do not create a wrapper", async t => {
  const f = await fixture(t);
  for (const args of [["--unknown", "value"], ["--socket"]]) {
    await assert.rejects(f.generate(args), error => {
      assert.match(error.stderr, /usage: node make-docker-wrapper/);
      return true;
    });
    await assert.rejects(stat(f.output), { code: "ENOENT" });
  }
});

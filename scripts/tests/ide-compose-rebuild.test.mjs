import assert from "node:assert/strict";
import { cp, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "./test-harness.mjs";
import { editorEnvironment, prepareRebuild } from "../../examples/devcontainers/verify-ide-rebuild.mjs";
import { checkRebuildDatabase, checkRebuildHooks } from "../../examples/devcontainers/verify-ide-compose-rebuild.mjs";

test("an isolated Xcode runner can find Homebrew tools without inheriting a foreign Docker endpoint", async () => {
  const env = editorEnvironment({ PATH: "/custom/bin:/usr/bin:/bin", DOCKER_HOST: "unix:///other", DOCKER_CONFIG: "/other",
    DOCKAIR_IDE_MEMORY: "512m", GH_TOKEN: "synthetic" });
  assert.deepEqual(env.PATH.split(":"), ["/custom/bin", "/usr/bin", "/bin", "/opt/homebrew/bin", "/usr/local/bin"]);
  assert.equal(env.DOCKAIR_IDE_MEMORY, "512m");
  for (const key of ["DOCKER_HOST", "DOCKER_CONFIG", "GH_TOKEN"]) assert.equal(env[key], undefined);
});

test("the Compose editor rebuild changes only the final image marker in the starter recipe", async t => {
  const path = await mkdtemp(join(tmpdir(), "dockair-compose-ide-"));
  t.after(() => rm(path, { recursive: true, force: true }));
  const template = new URL("../../examples/compose-development/", import.meta.url);
  await cp(template, path, { recursive: true });
  const original = await readFile(join(path, "Dockerfile"), "utf8");
  const config = await readFile(join(path, ".devcontainer/devcontainer.json"), "utf8");
  const spec = await prepareRebuild(path, true);
  assert.equal(await readFile(join(path, ".devcontainer/devcontainer.json"), "utf8"), config);
  const result = await readFile(join(path, "Dockerfile"), "utf8");
  assert.ok(result.startsWith(original));
  assert.ok(result.includes(spec.owner) && result.includes(spec.before) && !result.includes(spec.after));
  await assert.rejects(prepareRebuild(path, true));
  for (const hook of ["created", "started"]) {
    await writeFile(join(path, ".compose-" + hook + "-proof"), (hook + "\n").repeat(2));
  }
  assert.deepEqual(await checkRebuildHooks(path, 2), { created: 2, started: 2 });
  await assert.rejects(checkRebuildHooks(path, 1));
});

test("the rebuilt workspace must read its own committed row from the actual Compose peer", async () => {
  const token = "e7610d43-7190-4200-a667-002534acfdd8", app = "a".repeat(64), db = "b".repeat(64);
  const project = "dockair-ide-synthetic", name = project + "_database", ip = "192.0.2.7";
  const volume = { Name: name, Driver: "local", CreatedAt: "2026-11-01T00:00:00Z", Options: { type: "ext4" },
    Labels: { "com.docker.compose.project": project, "com.docker.compose.volume": "database" } };
  const details = { Id: db, State: { Running: true, Health: { Status: "healthy" } },
    Config: { Labels: { "com.docker.compose.project": project, "com.docker.compose.service": "db" } },
    NetworkSettings: { Networks: { [project + "_default"]: { IPAddress: ip } } },
    Mounts: [{ Type: "volume", Name: name, Destination: "/var/lib/postgresql/data", RW: true }] };
  let inserts = 0, peerToken = token, localCluster = "751001", address = ip;
  const docker = async args => {
    if (args[0] === "ps") return db + "\n";
    if (args[0] === "container") return JSON.stringify([details]);
    if (args[0] === "volume") return JSON.stringify([volume]);
    if (args.includes("cat")) return token + "\n";
    assert.ok(args.includes("psql"));
    if (args.includes(app)) {
      assert.equal(args[args.indexOf("-h") + 1], "db");
      if (args.at(-1).startsWith("BEGIN;")) { inserts++; return ""; }
      return [peerToken, "751001", address].join("|") + "\n";
    }
    assert.ok(args.includes(db) && args.includes("/var/run/postgresql"));
    return [token, localCluster, "local"].join("|") + "\n";
  };
  const probe = seed => checkRebuildDatabase(docker, project, app, token, seed);
  const before = await probe(true);
  assert.deepEqual(await probe(false), before);
  assert.equal(inserts, 1);
  peerToken = "00000000-0000-0000-0000-000000000000";
  await assert.rejects(probe(false), /committed row/);
  peerToken = token;
  localCluster = "9";
  await assert.rejects(probe(false), /same cluster/);
  localCluster = "751001";
  address = "192.0.2.13";
  await assert.rejects(probe(false), /by name/);
  address = ip;
  volume.Labels["com.docker.compose.project"] = "other";
  await assert.rejects(probe(false), assert.AssertionError);
  assert.equal(inserts, 1);
});

import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { isIPv4 } from "node:net";
import { join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

const uuid = /^[\da-f]{8}(-[\da-f]{4}){3}-[\da-f]{12}$/i;

export async function checkRebuildDatabase(docker, project, app, token, seed) {
  assert.match(token, uuid);
  const ids = (await docker(["ps", "-q", "--no-trunc", "--filter", "label=com.docker.compose.project=" + project,
    "--filter", "label=com.docker.compose.service=db"])).trim().split(/\s+/);
  assert.equal(ids.length, 1);
  assert.match(ids[0], /^[0-9a-f]{64}$/);
  assert.notEqual(ids[0], app);
  const [db] = JSON.parse(await docker(["container", "inspect", ids[0]]));
  assert.deepEqual([db.Id, db.Config.Labels["com.docker.compose.project"], db.Config.Labels["com.docker.compose.service"],
    db.State.Running, db.State.Health.Status], [ids[0], project, "db", true, "healthy"]);
  const mounts = db.Mounts.filter(m => m.Destination === "/var/lib/postgresql/data");
  assert.equal(mounts.length, 1);
  const name = project + "_database";
  assert.deepEqual([mounts[0].Type, mounts[0].Name, mounts[0].RW], ["volume", name, true]);
  const [volume] = JSON.parse(await docker(["volume", "inspect", name]));
  assert.deepEqual([volume.Name, volume.Driver, volume.Options.type,
    volume.Labels["com.docker.compose.project"], volume.Labels["com.docker.compose.volume"]],
  [name, "local", "ext4", project, "database"]);
  assert.ok(Number.isFinite(Date.parse(volume.CreatedAt)));
  const ip = db.NetworkSettings.Networks[project + "_default"].IPAddress;
  assert.ok(isIPv4(ip));

  const psql = (id, host, sql) => docker(["exec", "-e", "PGCONNECT_TIMEOUT=5", "-e", "PGOPTIONS=-c statement_timeout=5000",
    id, "psql", "-X", "-qAt", "-v", "ON_ERROR_STOP=1", "-h", host, "-U", "dockair", "-d", "development", "-c", sql]);
  if (seed) {
    // A separate connection below proves the transaction committed before asking the editor to rebuild.
    await psql(app, "db", "BEGIN; CREATE TABLE editor_rebuild_proof (token uuid PRIMARY KEY); "
      + "INSERT INTO editor_rebuild_proof VALUES ('" + token + "'); COMMIT;");
  }
  const query = "SELECT token, system_identifier, COALESCE(host(inet_server_addr()), 'local') "
    + "FROM editor_rebuild_proof CROSS JOIN pg_control_system()";
  const [peerResult, localResult, boot] = await Promise.all([psql(app, "db", query),
    psql(db.Id, "/var/run/postgresql", query), docker(["exec", db.Id, "cat", "/proc/sys/kernel/random/boot_id"])]);
  const [row, cluster, address] = peerResult.trim().split("|");
  assert.equal(row, token, "expected the first editor activation's committed row");
  assert.match(cluster, /^\d+$/);
  assert.equal(address, ip, "the editor app must address the inspected PostgreSQL service by name");
  assert.equal(localResult.trim(), [row, cluster, "local"].join("|"), "database guest and workspace must read the same cluster");
  assert.match(boot.trim(), uuid);
  return { container: db.Id, bootID: boot.trim(), address, storage: { row, cluster, volume: name, created: volume.CreatedAt } };
}

export async function checkRebuildHooks(workspace, count) {
  const read = name => readFile(join(workspace, ".compose-" + name + "-proof"), "utf8").catch(error => {
    if (error.code === "ENOENT") return "";
    throw error;
  });
  const expected = ["created\n".repeat(count), "started\n".repeat(count)];
  const deadline = Date.now() + 30_000;
  while (true) {
    const actual = await Promise.all([read("created"), read("started")]);
    if (actual.every((value, i) => value === expected[i])) return { created: count, started: count };
    if (Date.now() >= deadline || !actual.every((value, i) => expected[i].startsWith(value))) {
      assert.deepEqual(actual, expected, "each workspace guest must execute its Compose Dev Container lifecycle hooks once");
    }
    await sleep(250);
  }
}

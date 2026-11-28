import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { isIPv4 } from "node:net";
import { setTimeout as sleep } from "node:timers/promises";
import { promisify } from "node:util";

const execute = promisify(execFile);
const uuid = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;

export async function checkForwardedDatabase(session, docker, app, db, previous) {
  const { host, port, psql } = session.forwardedDatabase;
  assert.deepEqual([host, port], ["db", 5432]);
  assert.notEqual(app.Id, db.Id);
  for (const guest of [app, db]) {
    assert.deepEqual(guest.HostConfig.PortBindings ?? {}, {});
    assert.ok(Object.values(guest.NetworkSettings.Ports ?? {}).every(bindings => !bindings?.length),
      "the editor and database must have no published port");
  }
  const network = session.composeProject + "_default";
  const address = db.NetworkSettings.Networks[network].IPAddress;
  assert.ok(isIPv4(address));
  const boot = (await docker(["exec", db.Id, "cat", "/proc/sys/kernel/random/boot_id"])).trim();
  assert.match(boot, uuid);
  const args = ["-X", "-w", "-qAt", "-v", "ON_ERROR_STOP=1", "-U", "dockair", "-d", "development"];
  const guestQuery = sql => docker(["exec", db.Id, "psql", ...args, "-h", "/var/run/postgresql", "-c", sql]);
  const cluster = (await guestQuery("SELECT system_identifier FROM pg_control_system()")).trim();
  assert.match(cluster, /^\d+$/);
  const identity = { container: db.Id, boot, startedAt: db.State.StartedAt, address, cluster };
  if (previous) assert.deepEqual(identity, previous.identity, "the database guest and cluster must survive gateway restart");
  const password = db.Config.Env.find(value => value.startsWith("POSTGRES_PASSWORD="))?.slice("POSTGRES_PASSWORD=".length);
  assert.match(password ?? "", /^[0-9a-f]{48}$/);
  const env = { PATH: process.env.PATH, LC_ALL: "C", PGPASSWORD: password, PGCONNECT_TIMEOUT: "2", PGSSLMODE: "disable",
    PGGSSENCMODE: "disable", PGREQUIREAUTH: "scram-sha-256", PGOPTIONS: "-c statement_timeout=5000" };
  const macQuery = async sql => (await execute(psql, [...args, "-h", "127.0.0.1", "-p", String(port), "-c", sql],
    { env, timeout: 8000 })).stdout.trim();
  // Wait for the declarative editor forward before writing anything to its endpoint.
  const deadline = Date.now() + 30_000;
  while (true) {
    try {
      assert.equal(await macQuery("SELECT system_identifier, host(inet_server_addr()) FROM pg_control_system()"),
        cluster + "|" + address, "the Mac connection must reach the inspected Compose database over TCP");
      break;
    } catch (error) {
      if (Date.now() >= deadline || !/Connection refused|server closed the connection unexpectedly/.test(error.stderr ?? "")) throw error;
      await sleep(250);
    }
  }
  const select = "SELECT token FROM editor_forward_proof ORDER BY token";
  if (previous) assert.equal(await macQuery(select), previous.token);
  const token = randomUUID();
  await macQuery("BEGIN; " + (previous ? "" : "CREATE TABLE editor_forward_proof (token uuid PRIMARY KEY); ")
    + "INSERT INTO editor_forward_proof VALUES ('" + token + "'); COMMIT;");
  const rows = previous ? [previous.token, token].sort() : [token];
  assert.equal(await macQuery(select), rows.join("\n"), "a fresh Mac connection must see the committed rows");
  assert.equal((await guestQuery(select)).trim(), rows.join("\n"), "the database guest must see the Mac writes");
  return { identity, endpoint: "127.0.0.1:" + port, target: host + ":" + port, token, rows };
}

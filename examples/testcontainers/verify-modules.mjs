import assert from "node:assert/strict";
import { PostgreSqlContainer } from "@testcontainers/postgresql";
import { RedisContainer } from "@testcontainers/redis";
import { Client } from "pg";
import { createClient } from "redis";
import { getContainerRuntimeClient } from "testcontainers";

const name = process.argv[2];
assert.ok(name?.startsWith("dockair-modules-"));
assert.ok(process.env.DOCKER_HOST?.startsWith("unix://"));
assert.notEqual(process.env.TESTCONTAINERS_RYUK_DISABLED, "true");
const runtime = await getContainerRuntimeClient();
assert.equal(runtime.info.containerRuntime.remoteSocketPath, new URL(process.env.DOCKER_HOST).pathname);
assert.equal(runtime.info.containerRuntime.operatingSystem, "DockAir on macOS");

const started = [];
try {
  // Database entrypoints need Linux ownership changes that host-backed volumes
  // cannot provide. These disposable recipes keep data on the guest root disk.
  // Retain both module defaults: PostgreSQL health/listening-port readiness and Redis log readiness.
  const results = await Promise.allSettled([
    new PostgreSqlContainer("postgres:17.6-alpine")
      .withName(name + "-postgres").withDatabase("dockair").withUsername("dockair").withPassword("module-test")
      .withEnvironment({ PGDATA: "/var/lib/postgresql/dockair-data" }),
    new RedisContainer("redis:7.4.5-alpine")
      .withName(name + "-redis").withPassword("module-test").withWorkingDir("/tmp"),
  ].map(async module => {
    const container = await module.withPlatform("linux/arm64").withResourcesQuota({ memory: 0.5, cpu: 1 }).start();
    started.push(container);
    return container;
  }));
  for (const result of results) if (result.status === "rejected") throw result.reason;
  const [postgres, redis] = results.map(result => result.value);
  assert.equal(postgres.getHost(), "127.0.0.1");
  assert.equal(redis.getHost(), "127.0.0.1");
  assert.notEqual(postgres.getPort(), redis.getPort());

  async function queryDatabase(fn) {
    const client = new Client({ connectionString: postgres.getConnectionUri(), connectionTimeoutMillis: 5000 });
    try { await client.connect(); await fn(client); } finally { await client.end(); }
  }
  await queryDatabase(async client => {
    await client.query("CREATE TABLE proof (id integer PRIMARY KEY, value text NOT NULL)");
    await client.query("INSERT INTO proof VALUES ($1, $2)", [1, "postgres-native-ok"]);
    assert.deepEqual((await client.query("SELECT * FROM proof")).rows, [{ id: 1, value: "postgres-native-ok" }]);
  });
  await postgres.snapshot();
  await queryDatabase(client => client.query("INSERT INTO proof VALUES (2, 'after-snapshot')"));
  await postgres.restoreSnapshot();
  await queryDatabase(async client => {
    assert.deepEqual((await client.query("SELECT * FROM proof")).rows, [{ id: 1, value: "postgres-native-ok" }]);
  });

  const redisClient = createClient({
    url: redis.getConnectionUrl(), socket: { connectTimeout: 5000, reconnectStrategy: false },
  });
  redisClient.on("error", error => console.error("Redis client:", error));
  try {
    await redisClient.connect();
    assert.equal(await redisClient.ping(), "PONG");
    assert.equal(await redisClient.set("dockair:proof", "redis-native-ok"), "OK");
    assert.equal(await redisClient.get("dockair:proof"), "redis-native-ok");
    assert.equal(await redisClient.del("dockair:proof"), 1);
    assert.equal(await redisClient.get("dockair:proof"), null);
  } finally {
    if (redisClient.isOpen) await redisClient.quit();
  }
} finally {
  const stopped = await Promise.allSettled(started.map(container =>
    container.stop({ timeout: 1000, remove: true, removeVolumes: true })));
  for (const result of stopped) if (result.status === "rejected") throw result.reason;
}
console.log("testcontainers-modules-ok: PostgreSQL queries/snapshot/restore and authenticated Redis operations");

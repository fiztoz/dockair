import assert from "node:assert/strict";
import { glob, readFile, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;
const hexID = /^[0-9a-f]{64}$/;

export async function shutdownMonitorCommand(s, since, until) {
  const command = s.dockerWrapper + " compose --project-name " + s.composeProject + " -f " + join(s.workspace, "compose.yaml")
    + " -f " + join(s.workspace, ".devcontainer/compose.editor.yaml") + " stop -t 0 app db";
  const seen = [];
  for await (const path of glob("*/window*/exthost/ms-vscode-remote.remote-containers/shutdownMonitor-*.log",
    { cwd: join(s.codeData, "logs") })) {
    for (const line of (await readFile(join(s.codeData, "logs", path), "utf8")).split("\n")) {
      const match = /^\[([^\]]+)\] Start: Run: (.*)$/.exec(line);
      if (match && match[2] === command && Date.parse(match[1]) >= since && Date.parse(match[1]) <= until) seen.push(match[1]);
    }
  }
  assert.equal(seen.length, 1, "the extension shutdown monitor must issue one scoped Compose stop for this window close");
  return seen[0];
}

export async function checkStopCompose(s, open, docker) {
  const project = s.composeProject;
  const trace = join(s.directory, "api-probe.jsonl");
  const workspace = join(s.workspace, "message.txt");
  const initial = await readFile(workspace, "utf8");
  const sentinelLabel = "com.dockair.tests.editor-shutdown=" + project;
  const listSentinels = () => docker(["ps", "-aq", "--no-trunc", "--filter", "label=" + sentinelLabel]);
  const inspect = async (ids) => JSON.parse(await docker(["inspect", ...ids]));
  const boot = async id => (await docker(["exec", id, "cat", "/proc/sys/kernel/random/boot_id"])).trim();
  const services = async () => {
    const ids = (await docker(["ps", "-aq", "--no-trunc", "--filter", "label=com.docker.compose.project=" + project])).trim().split(/\s+/);
    assert.ok(ids.length === 2 && ids.every(id => hexID.test(id)));
    const byName = Object.fromEntries((await inspect(ids)).map(g => [g.Config.Labels["com.docker.compose.service"], g]));
    assert.deepEqual(Object.keys(byName).sort(), ["app", "db"]);
    assert.equal(byName.app.Config.Labels["devcontainer.local_folder"], s.workspace);
    return byName;
  };
  const events = async () => {
    const data = await readFile(trace, "utf8").catch(error => {
      if (error.code !== "ENOENT") throw error;
      return "";
    });
    return data.split("\n").slice(0, -1).map(JSON.parse);
  };
  const nextSave = async previous => {
    const end = Date.now() + 240_000;
    while (Date.now() < end) {
      const all = await events();
      const error = all.find(e => e.event === "failed");
      assert.ok(!error, error?.message);
      const saved = all.find(e => e.event === "stop-compose-saved" && e.run !== previous);
      if (saved) {
        assert.match(saved.run, uuid);
        assert.ok(all.some(e => e.run === saved.run && e.event === "activation" && e.remote === "dev-container"
          && e.scheme === "vscode-remote" && e.path === "/app"));
        return saved;
      }
      await sleep(350);
    }
    throw Error("Timed out waiting for the isolated remote editor to save the workspace");
  };
  const closeWindow = async (run, ids) => {
    const start = Date.now();
    await writeFile(join(s.directory, "close-" + run), "", { flag: "wx" });
    while (Date.now() - start < 90_000) {
      const rows = await inspect(ids);
      if (rows.every(g => !g.State.Running && g.State.Status === "exited")) {
        assert.deepEqual(rows.map(g => g.Id), ids);
        assert.ok((await events()).some(e => e.run === run && e.event === "stop-compose-closing"));
        const end = Date.now();
        return { stopMs: end - start, commandAt: await shutdownMonitorCommand(s, start, end) };
      }
      await sleep(600);
    }
    throw Error("Closing the last workspace window did not stop both retained Compose containers");
  };
  const volumeName = project + "_database";
  const volumeCreated = async () => {
    const [volume] = JSON.parse(await docker(["volume", "inspect", volumeName]));
    assert.equal(volume.Labels["com.docker.compose.project"], project);
    assert.equal(volume.Options.type, "ext4");
    assert.ok(Number.isFinite(Date.parse(volume.CreatedAt)));
    return volume.CreatedAt;
  };
  const sql = async (db, query) => (await docker(["exec", db, "psql", "-X", "-qAt", "-v", "ON_ERROR_STOP=1",
    "-h", "/var/run/postgresql", "-U", "dockair", "-d", "development", "-c", query])).trim();
  await docker(["image", "inspect", "alpine:3.22", "mcr.microsoft.com/devcontainers/base:alpine3.22", "postgres:17.6-alpine"]);
  assert.equal((await listSentinels()).trim(), "");
  try {
    const sentinel = (await docker(["run", "-d", "--pull", "never", "--network", "none", "--cpus", "1", "--memory", "256m",
      "--label", sentinelLabel, "--label", "com.docker.compose.project=" + project + "-other", "alpine:3.22", "sleep", "3600"])).trim();
    assert.match(sentinel, hexID);
    const sentinelBoot = await boot(sentinel);
    assert.match(sentinelBoot, uuid);
    const rounds = [];
    for (let i = 0; i < 2; i++) {
      const first = rounds[0];
      await open();
      const saved = await nextSave(first?.run);
      assert.equal(saved.before, first?.after ?? initial);
      assert.equal(saved.after, saved.before + saved.run + "\n");
      const { app, db } = await services();
      assert.ok(app.State.Running && db.State.Running && db.State.Health.Status === "healthy");
      assert.equal(db.Mounts.find(m => m.Destination === "/var/lib/postgresql/data")?.Name, volumeName);
      assert.equal(await readFile(workspace, "utf8"), saved.after);
      assert.equal(await docker(["exec", app.Id, "cat", "/app/message.txt"]), saved.after);
      const ids = [app.Id, db.Id];
      const boots = [await boot(app.Id), await boot(db.Id)];
      assert.ok(boots.every(id => uuid.test(id)));
      const cluster = await sql(db.Id, "SELECT system_identifier FROM pg_control_system()");
      assert.match(cluster, /^\d+$/);
      const created = await volumeCreated();
      const readRows = () => sql(db.Id, "SELECT token FROM editor_shutdown_proof ORDER BY token");
      if (first) {
        assert.deepEqual(ids, first.ids);
        assert.equal(cluster, first.cluster);
        assert.equal(created, first.volumeCreated);
        assert.equal(await readRows(), first.run);
        assert.ok(boots.every((id, n) => id !== first.boots[n]), "both guests must have booted again");
        assert.equal(await docker(["exec", app.Id, "cat", "/tmp/dockair-shutdown-proof"]), first.run);
      } else {
        await docker(["exec", app.Id, "sh", "-ec", 'printf %s "$1" > /tmp/dockair-shutdown-proof', "--", saved.run]);
        await sql(db.Id, "CREATE TABLE editor_shutdown_proof (token uuid PRIMARY KEY)");
      }
      await sql(db.Id, "INSERT INTO editor_shutdown_proof VALUES ('" + saved.run + "')");
      const rows = [saved.run, ...(first ? [first.run] : [])].sort();
      assert.equal(await readRows(), rows.join("\n"));
      const stop = await closeWindow(saved.run, ids);
      assert.equal(await volumeCreated(), created);
      assert.equal(await boot(sentinel), sentinelBoot);
      rounds.push({ ids, boots, cluster, volumeCreated: created, run: saved.run, after: saved.after, ...stop, rows });
    }
    return { rounds, sentinel, sentinelBoot, volume: volumeName };
  } finally {
    const ids = (await listSentinels()).trim().split(/\s+/).filter(Boolean);
    for (const id of ids) {
      const [entry] = await inspect([id]);
      assert.equal(entry.Config.Labels["com.dockair.tests.editor-shutdown"], project);
      assert.equal(entry.Config.Labels["com.docker.compose.project"], project + "-other");
      await docker(["rm", "-fv", id]);
    }
    assert.equal((await listSentinels()).trim(), "");
  }
}

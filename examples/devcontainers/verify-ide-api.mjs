// Supported VS Code API evidence, kept separate from manual editor checkpoints.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { glob, readFile, readdir, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { promisify } from "node:util";
import { fileURLToPath } from "node:url";
import { validateAPIEvidence, validateNodeDebugEvidence, verifyResolverInspection } from "./ide-api-evidence.mjs";
import { checkForwardedHTTP, requireRefused } from "./verify-ide-forwarding.mjs";
import { checkForwardedDatabase } from "./verify-ide-forward-db.mjs";
import { checkStopCompose } from "./verify-ide-stop-compose.mjs";
import { checkSourceControl } from "./verify-ide-scm.mjs";
import { checkRebuild, editorEnvironment } from "./verify-ide-rebuild.mjs";

const execute = promisify(execFile);
async function checkCompose(s, manifest, example, editorProcess, inspectReconnect) {
  const docker = async args => (await execute(s.dockerWrapper, args, { timeout: 35_000 })).stdout;
  const service = async name => {
    const id = (await docker(["ps", "-q", "--filter", "label=com.docker.compose.project=" + s.composeProject,
      "--filter", "label=com.docker.compose.service=" + name])).trim();
    assert.match(id, /^[a-f0-9]+$/, "one running " + name + " service");
    return JSON.parse(await docker(["inspect", id]))[0];
  };
  const waitForSave = async (round, run) => {
    const deadline = Date.now() + (round === 1 ? 240_000 : s.nodeDebug ? 75_000 : 45_000);
    const probeLog = join(s.directory, "api-probe.jsonl");
    while (Date.now() < deadline) {
      const contents = await readFile(probeLog, "utf8").catch(error => {
        if (error.code === "ENOENT") return "";
        throw error;
      });
      const events = contents.split("\n").slice(0, -1).map(JSON.parse);
      const failed = events.find(event => event.event === "failed");
      assert.ok(!failed, failed?.message);
      const saved = events.find(event => event.event === "compose-editor-saved" && event.round === round && (!run || event.run === run));
      if (saved) {
        assert.ok(events.some(event => event.event === "activation" && event.run === saved.run
          && event.remote === "dev-container" && event.scheme === "vscode-remote" && event.path === s.remoteWorkspace));
        assert.ok(saved.saved && !saved.dirty && !saved.closed);
        return saved;
      }
      await new Promise(resolve => setTimeout(resolve, 500));
    }
    throw Error("Timed out waiting for remote Compose editor save " + round + ". Logs: " + s.codeData + "/logs");
  };
  const verifyContents = async event => {
    const filename = ".dockair-compose-editor-" + event.run + (s.editorUser ? ".py" : ".txt");
    const guestPath = s.remoteWorkspace + "/" + filename;
    const source = await readFile(join(s.workspace, filename), "utf8");
    assert.equal(await docker(["exec", s.containerID, "cat", guestPath]), source);
    if (!s.editorUser) {
      assert.equal(source, "compose-editor:" + event.run + ":" + event.round + ":" + event.challenge + "\n");
      return;
    }
    assert.equal(event.exitCode, 0, "the editor's Python task must exit successfully");
    const template = await readFile(join(example, "api-probe/nonroot-task.py"), "utf8");
    assert.equal(source, template.replace("__DOCKAIR_CHALLENGE__", event.challenge));
    const suffix = "." + event.round + ".json";
    const receipt = await readFile(join(s.workspace, filename + suffix), "utf8");
    assert.equal(await docker(["exec", s.containerID, "cat", guestPath + suffix]), receipt);
    const proof = JSON.parse(receipt);
    assert.ok(s.editorUser.uid > 0);
    assert.deepEqual(proof, { challenge: event.challenge, platform: "linux", uid: s.editorUser.uid,
      user: s.editorUser.name, cwd: s.remoteWorkspace, source: guestPath, sha256: createHash("sha256").update(source).digest("hex") });
    return proof;
  };
  const verifyDebugger = async event => {
    const source = await readFile(join(example, "node-debug/orders.cjs"), "utf8");
    const base = ".dockair-order-" + event.challenge;
    const guestFile = s.remoteWorkspace + "/orders.cjs";
    assert.equal(await docker(["exec", s.containerID, "cat", guestFile]), source);
    const readReceipt = async name => {
      const file = base + "." + name + ".json";
      const saved = await readFile(join(s.workspace, file), "utf8");
      assert.equal(await docker(["exec", s.containerID, "cat", s.remoteWorkspace + "/" + file]), saved);
      return JSON.parse(saved);
    };
    return validateNodeDebugEvidence({ event, ready: await readReceipt("ready"), done: await readReceipt("done"),
      source, file: guestFile, uid: s.editorUser?.uid ?? 0 });
  };
  const verifyFormattedFile = async event => {
    const name = "format-" + event.challenge + ".js";
    assert.equal(event.formattedFile, s.remoteWorkspace + "/" + name);
    const expected = "export const receipt = { id: '" + event.challenge + "', ok: true }\n";
    assert.equal(await readFile(join(s.workspace, name), "utf8"), expected);
    assert.equal(await docker(["exec", s.containerID, "cat", event.formattedFile]), expected);
    return event.formattedFile;
  };
  const sourceControl = async (phase, content, event) => {
    const file = s.remoteWorkspace + "/" + s.scm.file;
    if (event) assert.deepEqual(event.git, { command: phase === "staged" ? "git.stageAll" : "git.unstageAll", file, content });
    const guest = ["exec", "--user", s.editorUser.name, s.containerID];
    return checkSourceControl(s.scm, phase, content,
      args => docker([...guest, "git", "--no-optional-locks", "-C", s.remoteWorkspace, ...args]),
      () => readFile(join(s.workspace, s.scm.file), "utf8"), () => docker([...guest, "cat", file]));
  };
  const first = await waitForSave(1);
  const app = await service("app");
  const db = await service("db");
  assert.equal(app.Config.Labels["devcontainer.local_folder"], s.workspace);
  assert.equal(app.HostConfig.Memory, s.editorMemoryBytes, "expected memory from the Compose editor configuration");
  assert.equal(db.State.Health.Status, "healthy");
  if (s.nodeDebug) assert.ok(!app.NetworkSettings.Ports?.["9229/tcp"]?.length, "debugger must use guest loopback");
  s.containerID = app.Id;
  s.nativeStartedAt = app.State.StartedAt;
  s.image = app.Config.Image;
  await writeFile(manifest, JSON.stringify(s, null, 2));
  const beforeTask = await verifyContents(first);
  const beforeDebug = s.nodeDebug && await verifyDebugger(first);
  const beforeFormatting = s.formatter && await verifyFormattedFile(first);
  const edit = "editor:" + first.challenge + "\n";
  const staged = s.scm && await sourceControl("staged", edit, first);
  const checkClient = inspectReconnect || s.editorForwardPort || s.forwardedDatabase;
  const beforeClient = checkClient && await editorProcess();
  if (checkClient) assert.ok(beforeClient, "expected an isolated VS Code process");
  const beforeTunnel = s.editorForwardPort && await checkForwardedHTTP(s, docker);
  const beforeDB = s.forwardedDatabase && await checkForwardedDatabase(s, docker, app, db);
  console.log("Clean initial editor save verified on the host and app, PostgreSQL is healthy.");
  const outage = await execute(process.execPath, [join(example, "verify-reconnect.mjs"), manifest],
    { timeout: 100_000, env: s.forwardedDatabase ? editorEnvironment(process.env) : process.env });
  console.log(outage.stdout.trim());
  if (s.scm) await sourceControl("staged", edit);
  const challenge = randomUUID();
  await writeFile(join(s.directory, "compose-reconnected.json"), JSON.stringify({ run: first.run, challenge }), { flag: "wx" });
  const second = await waitForSave(2, first.run);
  assert.equal(second.challenge, challenge);
  const afterTask = await verifyContents(second);
  const afterDebug = s.nodeDebug && await verifyDebugger(second);
  const afterFormatting = s.formatter && await verifyFormattedFile(second);
  const unstaged = s.scm && await sourceControl("unstaged", edit, second);
  const afterTunnel = s.editorForwardPort && await checkForwardedHTTP(s, docker);
  if (afterTunnel) {
    assert.deepEqual(await editorProcess(), beforeClient, "the isolated editor process changed during recovery");
    assert.deepEqual([afterTunnel.id, afterTunnel.startedAt, afterTunnel.boot],
      [beforeTunnel.id, beforeTunnel.startedAt, beforeTunnel.boot]);
    assert.equal(afterTunnel.listener, beforeTunnel.listener, "the app's loopback listener restarted");
    assert.notEqual(afterTunnel.token, beforeTunnel.token);
  }
  const appAfter = await service("app");
  const dbAfter = await service("db");
  assert.deepEqual([appAfter.Id, appAfter.State.StartedAt, dbAfter.Id, dbAfter.State.StartedAt],
    [app.Id, app.State.StartedAt, db.Id, db.State.StartedAt]);
  const result = JSON.parse(await readFile(manifest, "utf8"));
  result.composeEditor = { run: first.run, before: first.at, after: second.at, app: app.Id, db: db.Id, editorMemoryBytes: app.HostConfig.Memory };
  if (beforeDB) {
    const after = await checkForwardedDatabase(s, docker, appAfter, dbAfter, beforeDB);
    assert.deepEqual(await editorProcess(), beforeClient, "the isolated editor process changed during recovery");
    result.composeEditor.forwardedDatabase = { before: beforeDB, after, editor: beforeClient };
  }
  if (inspectReconnect) {
    assert.deepEqual(await editorProcess(), beforeClient, "the editor process changed during reconnection");
    assert.equal(second.pid, first.pid, "the editor extension host changed during reconnection");
    const logs = [];
    const directory = join(s.codeData, "logs");
    for await (const file of glob("*/window*/exthost/ms-vscode-remote.remote-containers/remoteContainers-*.log", { cwd: directory })) {
      logs.push(await readFile(join(directory, file), "utf8"));
    }
    result.composeEditor.resolver = verifyResolverInspection(logs, s.dockerWrapper, app.Id,
      result.reconnectChecks.at(-1), first.at, second.at);
    console.log("Dev Containers automatically inspected the running workspace across the socket outage:",
      JSON.stringify(result.composeEditor.resolver));
  }
  if (s.editorUser) result.composeEditor.tasks = [beforeTask, afterTask];
  if (s.nodeDebug) result.composeEditor.debugger = [beforeDebug, afterDebug];
  if (s.scm) result.composeEditor.sourceControl = [staged, unstaged];
  if (s.formatter) {
    const { id, version } = s.formatter;
    assert.ok(!(await readdir(s.codeExtensions)).some(name => name.startsWith(id + "-")),
      "the workspace formatter must be installed only in the remote server");
    const verifier = await readFile(join(example, "api-probe/formatter-proof.py"), "utf8");
    const remote = JSON.parse(await docker(["exec", "--user", s.editorUser?.name ?? "root", s.containerID,
      "python3", "-c", verifier, id, version]));
    assert.equal(remote.platform, "linux");
    result.composeEditor.formatter = { ...remote, files: [beforeFormatting, afterFormatting] };
  }
  if (afterTunnel) result.composeEditor.forwardedHTTP = { before: beforeTunnel, after: afterTunnel, editor: beforeClient };
  await writeFile(manifest, JSON.stringify(result, null, 2));
  console.log("devcontainers-compose-editor-ok: two clean remote editor saves, private gateway recovery, same app and database");
  if (s.editorUser) console.log("devcontainers-nonroot-editor-ok: saved Python ran twice in /app as " + s.editorUser.name + " (Linux UID " + s.editorUser.uid + ")");
  if (s.nodeDebug) console.log("devcontainers-node-debug-ok: attached twice, evaluated the paused Linux worker, resumed both guest jobs");
  if (s.scm) console.log("devcontainers-source-control-ok: staged the saved file, recovered its Git index, unstaged it and retained the edit");
  if (s.formatter) console.log("devcontainers-remote-formatter-ok: " + s.formatter.id + "@" + s.formatter.version
    + " installed and activated in Linux, two fresh formatted files verified on Mac and in the guest");
  if (afterTunnel) console.log("devcontainers-forward-http-ok: two fresh guest responses on Mac localhost:" + s.editorForwardPort
    + ", no Docker bindings, same isolated editor and guest boot across gateway restart");
  if (beforeDB) console.log("devcontainers-forward-db-ok: Mac psql committed and read rows through Code's db:5432 forward before and after gateway restart");
}
if (process.argv[2] === "run") {
  const manifest = process.argv[3];
  const inspectReconnect = process.argv[4] === "--inspect-reconnect";
  assert.ok(manifest && process.argv.length === (inspectReconnect ? 5 : 4),
    "usage: node verify-ide-api.mjs run SESSION [--inspect-reconnect]");
  const s = JSON.parse(await readFile(manifest, "utf8"));
  if (inspectReconnect) assert.ok(s.composeProject && s.editorUser && !s.rebuild,
    "prepare with --compose --non-root to verify a remote task after recovery");
  assert.ok(s.directory.startsWith("/private/tmp/dockair-ide-"));
  assert.equal(manifest, join(s.directory, "session.json"));
  assert.equal(s.codeData, join(s.directory, "code-data"));
  assert.equal(s.codeExtensions, join(s.directory, "code-extensions"));
  const stopCompose = s.shutdownAction === "stopCompose";
  assert.ok(stopCompose ? s.composeProject && !s.rebuild && !inspectReconnect : s.shutdownAction === "none");
  const args = s.apiProbeArgs ?? s.codeArgs;
  assert.ok(args.includes("--folder-uri"), "prepare with DOCKAIR_IDE_API_PROBE=1");
  const example = fileURLToPath(new URL(".", import.meta.url));
  const options = { timeout: 35_000, maxBuffer: 8 * 1024 * 1024 };
  const editorProcess = async () => {
    const output = (await execute("/bin/ps", ["-axo", "pid,ppid,args"], options)).stdout;
    const roots = output.split("\n").filter(row => row.includes("/Applications/Visual Studio Code.app/Contents/MacOS/Code ")
      && row.includes("--user-data-dir " + s.codeData + " "));
    assert.ok(roots.length <= 1, "refuse ambiguous isolated client ownership");
    if (!roots.length) return;
    const pid = Number(roots[0].trim().split(/\s+/)[0]);
    const startedAt = (await execute("/bin/ps", ["-p", String(pid), "-o", "lstart="], options)).stdout.trim();
    assert.ok(startedAt);
    return { pid, startedAt };
  };
  const closeClient = async () => {
    const client = await editorProcess();
    if (!client) return;
    const { pid } = client;
    process.kill(pid, "SIGTERM");
    for (let i = 0; i < 100; i++) {
      try { process.kill(pid, 0); } catch { return; }
      await new Promise(resolve => setTimeout(resolve, 100));
    }
    throw Error("isolated client did not exit");
  };
  const entries = async () => (await readFile(join(s.directory, "api-probe.jsonl"), "utf8")).trim().split("\n").map(JSON.parse);
  const existing = new Set((await entries().catch(() => [])).map(entry => entry.run));
  try {
    await closeClient();
    if (s.composeProject || s.rebuild) {
      assert.equal(existing.size, 0, "use a fresh editor workspace");
      const cleanEnvironment = s.forwardedDatabase || stopCompose ? editorEnvironment(process.env) : Object.fromEntries(Object.entries(process.env).filter(([key]) =>
        !/^(DOCKER_|COMPOSE_|BUILDX_)/.test(key) && key !== "BUILDKIT_HOST"));
      const scoped = { ...options, env: { ...cleanEnvironment, DOCKER_HOST: "unix://" + s.socket,
        DOCKER_CONFIG: s.dockerConfig, PATH: s.directory + ":" + cleanEnvironment.PATH } };
      assert.equal((await execute(s.dockerWrapper, ["ps", "-aq"], scoped)).stdout.trim(), "", "expected an empty private gateway");
      if (s.editorForwardPort) await requireRefused(s.editorForwardPort);
      if (s.forwardedDatabase) await requireRefused(s.forwardedDatabase.port);
      const open = () => execute("/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code", args, scoped);
      if (stopCompose) {
        const docker = async argv => (await execute(s.dockerWrapper, argv, scoped)).stdout;
        s.composeShutdown = await checkStopCompose(s, open, docker);
        await writeFile(manifest, JSON.stringify(s, null, 2));
        console.log("devcontainers-stop-compose-ok: both window closes stopped app and db, reopening resumed the original containers and volume");
      } else {
        await open();
        if (s.rebuild) await checkRebuild(s, manifest, editorProcess);
        else await checkCompose(s, manifest, example, editorProcess, inspectReconnect);
      }
    } else {
      await execute("/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code", args, options);
      let activation;
      const readyDeadline = Date.now() + 120_000;
      while (Date.now() < readyDeadline) {
        activation = (await entries().catch(() => [])).findLast(entry => entry.event === "activation"
          && entry.scheme === "vscode-remote" && !existing.has(entry.run));
        if (activation) break;
        await new Promise(resolve => setTimeout(resolve, 1000));
      }
      assert.ok(activation, "the isolated remote API probe did not activate");
      console.log("Fresh remote API run: " + activation.run + "; guest " + s.containerID);
      const cadenceAt = Date.parse(activation.at) + 125_000;
      await new Promise(resolve => setTimeout(resolve, Math.max(0, cadenceAt - Date.now())));
      for (let round = 1; round <= 2; round++) {
        const result = await execute(process.execPath,
          [join(example, "verify-reconnect.mjs"), manifest, "--during-save"], { ...options, timeout: 100_000 });
        console.log("Gateway outage " + round + ":\n" + result.stdout);
        const latest = JSON.parse(await readFile(manifest, "utf8")).reconnectChecks.at(-1);
        const saveDeadline = Date.now() + 30_000;
        let saved = false;
        while (Date.now() < saveDeadline) {
          const run = (await entries()).filter(entry => entry.run === activation.run);
          assert.ok(!run.some(entry => ["failed", "error"].includes(entry.event)), "API probe failed during the outage");
          saved = run.some(entry => entry.event === "document-round-ok" && entry.round >= latest.saveRound);
          if (saved) break;
          await new Promise(resolve => setTimeout(resolve, 500));
        }
        assert.ok(saved, "the scheduled save must recover before the next outage");
      }
      const deadline = Date.parse(activation.at) + 20 * 60_000;
      let completed = false;
      let lastReport = 0;
      while (Date.now() < deadline) {
        const run = (await entries()).filter(entry => entry.run === activation.run);
        assert.ok(!run.some(entry => ["failed", "error"].includes(entry.event)), "live API probe failed; see its retained log");
        if (run.some(entry => entry.event === "completed")) { completed = true; break; }
        if (Date.now() - lastReport >= 60_000) {
          console.log("API soak: " + run.filter(entry => entry.event === "document-round-ok").length + " clean document saves; same client run.");
          lastReport = Date.now();
        }
        await new Promise(resolve => setTimeout(resolve, 5000));
      }
      assert.ok(completed, "API soak exceeded its twenty-minute deadline");
      const result = await execute(process.execPath, [fileURLToPath(import.meta.url), manifest, "--reconnect"], options);
      console.log(result.stdout);
    }
  } catch (error) {
    if (s.rebuild) {
      s.rebuild.failure = { at: new Date().toISOString(), message: error.message };
      await writeFile(manifest, JSON.stringify(s, null, 2) + "\n");
    }
    throw error;
  } finally {
    try {
      await closeClient();
      if (s.forwardedDatabase) await requireRefused(s.forwardedDatabase.port);
    } finally {
      const cleanup = await execute(process.execPath, [join(example, "verify-ide.mjs"), "cleanup", manifest],
        { ...options, timeout: 180_000 });
      console.log(cleanup.stdout);
    }
  }
  process.exit(0);
}
const manifest = process.argv[2];
const recovery = process.argv[3] === "--reconnect";
assert.ok(manifest && process.argv.slice(3).every(value => value === "--reconnect"),
  "usage: node verify-ide-api.mjs /private/tmp/dockair-ide-SESSION/session.json [--reconnect]");
const session = JSON.parse(await readFile(manifest, "utf8"));
assert.ok(session.directory.startsWith("/private/tmp/dockair-ide-"));
assert.equal(manifest, join(session.directory, "session.json"));
assert.equal(session.workspace, join(session.directory, "dockair-workspace"));
assert.equal(session.dockerWrapper, join(session.directory, "docker"));
const entries = (await readFile(join(session.directory, "api-probe.jsonl"), "utf8")).trim().split("\n").map(JSON.parse);
const { activation, run, completed, elapsedMs, documents, files, restarts } =
  validateAPIEvidence(entries, session.reconnectChecks, { recovery });
const options = { timeout: 35_000, maxBuffer: 4 * 1024 * 1024 };
const docker = async args => (await execute(session.dockerWrapper, args, options)).stdout;
const [details] = JSON.parse(await docker(["inspect", "--type", "container", session.containerID]));
assert.equal(details.Config.Labels["devcontainer.local_folder"], session.workspace);
assert.equal(details.State.Running, true);
assert.equal(details.State.StartedAt, session.nativeStartedAt);
for (const [filename, kind, round] of [
  [".dockair-api-fs.txt", "filesystem", files.at(-1).round],
  [".dockair-api-document-" + activation.run + ".txt", "document", documents.at(-1).round],
]) {
  const value = await readFile(join(session.workspace, filename), "utf8");
  assert.ok(value.startsWith(kind + ":" + activation.run + ":" + round + ":"));
  assert.match(value, /^[^\n]+\n$/);
  assert.equal(await docker(["exec", session.containerID, "cat", session.remoteWorkspace + "/" + filename]), value);
}
const result = {
  run: activation.run, activationAt: activation.at, completedAt: completed.at, elapsedMs,
  documents: documents.length, files: files.length, gatewayOutages: restarts.length,
  maxOperationMs: Math.max(...run.filter(entry => entry.event === "end").map(entry => entry.elapsedMs)),
  slowWarnings: run.filter(entry => entry.event === "slow").length,
  memoryBytes: details.HostConfig.Memory, nativeStartedAt: details.State.StartedAt,
};
session.apiProbeResults ??= [];
session.apiProbeResults.push(result);
await writeFile(manifest, JSON.stringify(session, null, 2) + "\n");
console.log(JSON.stringify(result, null, 2));
console.log("devcontainers-ide-api-ok: fifteen-minute save/read-back probe, clean document states and unchanged guest; no manual editor certification");

// Supported VS Code API evidence, kept separate from manual editor checkpoints.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { readFile, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { promisify } from "node:util";
import { fileURLToPath } from "node:url";

const execute = promisify(execFile);
if (process.argv[2] === "run") {
  const manifest = process.argv[3];
  assert.ok(manifest, "usage: node verify-ide-api.mjs run SESSION");
  const s = JSON.parse(await readFile(manifest, "utf8"));
  assert.ok(s.directory.startsWith("/private/tmp/dockair-ide-"));
  assert.equal(manifest, join(s.directory, "session.json"));
  assert.equal(s.codeData, join(s.directory, "code-data"));
  assert.equal(s.codeExtensions, join(s.directory, "code-extensions"));
  assert.equal(s.shutdownAction, "none");
  const args = s.apiProbeArgs ?? s.codeArgs;
  assert.ok(args.includes("--folder-uri"), "prepare with DOCKAIR_IDE_API_PROBE=1");
  const example = fileURLToPath(new URL(".", import.meta.url));
  const options = { timeout: 35_000, maxBuffer: 8 * 1024 * 1024 };
  const closeClient = async () => {
    const output = (await execute("/bin/ps", ["-axo", "pid,ppid,args"], options)).stdout;
    const roots = output.split("\n").filter(row => row.includes("/Applications/Visual Studio Code.app/Contents/MacOS/Code ")
      && row.includes("--user-data-dir " + s.codeData + " "));
    assert.ok(roots.length <= 1, "refuse ambiguous isolated client ownership");
    if (!roots.length) return;
    const pid = Number(roots[0].trim().split(/\s+/)[0]);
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
  } finally {
    try { await closeClient(); } finally {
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
const activation = entries.findLast(entry => entry.event === "activation" && entry.scheme === "vscode-remote");
assert.ok(activation, "launch the prepared API-probe client and wait for remote activation");
assert.equal(activation.remote, "dev-container");
const run = entries.filter(entry => entry.run === activation.run);
assert.ok(!run.some(entry => ["failed", "error"].includes(entry.event)), "the API probe recorded a failure");
assert.ok(run.filter(entry => entry.event === "end").every(entry => entry.elapsedMs <= 30_000), "a delayed operation cannot certify responsiveness");
const completed = run.find(entry => entry.event === "completed");
assert.ok(completed, "wait for the full fifteen-minute API probe to complete");
const elapsedMs = Date.parse(completed.at) - Date.parse(activation.at);
assert.ok(elapsedMs >= 900_000, "the measured run must last at least fifteen minutes");
const documents = run.filter(entry => entry.event === "document-round-ok");
const files = run.filter(entry => entry.event === "fs-round-ok");
assert.ok(documents.length >= 6 && files.length >= 6);
const states = run.filter(entry => entry.event === "save-state");
assert.equal(states.length, documents.length);
assert.ok(states.every(entry => entry.saved && !entry.dirty && !entry.closed));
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
const restarts = (session.reconnectChecks ?? []).filter(check => check.execOnce && check.apiRun === activation.run
  && Date.parse(check.startedAt) >= Date.parse(activation.at)
  && Date.parse(check.completedAt) <= Date.parse(completed.at));
if (recovery) {
  assert.ok(restarts.length >= 2, "replay at least two timed gateway outages during the same API run");
  assert.ok(new Set(restarts.map(check => check.saveRound)).size >= 2, "the outages must challenge different fresh saves");
  for (const check of restarts) {
    const starts = run.filter(entry => entry.event === "start" && entry.round === check.saveRound && entry.kind.startsWith("document."));
    assert.ok(starts.some(start => Date.parse(start.at) >= Date.parse(check.inspectionStartedAt)
      && Date.parse(start.at) < Date.parse(check.gatewayReadyAt)
      && run.some(end => end.event === "end" && end.kind === start.kind && end.round === start.round
        && Date.parse(end.at) >= Date.parse(check.gatewayReadyAt))), "a fresh document API call must actually wait across each outage");
  }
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

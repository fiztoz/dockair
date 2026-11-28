import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { chmod, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { node, test } from "./test-harness.mjs";
import { validateNodeDebugEvidence, verifyResolverInspection } from "../../examples/devcontainers/ide-api-evidence.mjs";
import { prepareSourceControl, checkSourceControl } from "../../examples/devcontainers/verify-ide-scm.mjs";

const execute = promisify(execFile);
const verifier = fileURLToPath(new URL("../../examples/devcontainers/verify-ide-api.mjs", import.meta.url));
const epoch = Date.parse("2026-10-07T00:00:00.000Z");
const at = ms => new Date(epoch + ms).toISOString();

test("editor reconnect requires the resolver's own inspect to span the verified socket outage", () => {
  const wrapper = "/private/tmp/test/docker", id = "a".repeat(64);
  const command = "Run: " + wrapper + " inspect --type container " + id;
  const outage = { startedAt: at(100), inspectionStartedAt: at(250), gatewayStartRequestedAt: at(8250),
    gatewayReadyAt: at(8450), completedAt: at(8500) };
  const lines = [
    "[" + at(150) + "] Start: Reconnection attempt 1",
    "[" + at(200) + "] Start: " + command,
    "[" + at(8400) + "] Stop (8200 ms): " + command,
    "[" + at(8400) + "] Stop (8250 ms): Reconnection attempt 1",
  ];
  const verify = logs => verifyResolverInspection(logs, wrapper, id, outage, at(0), at(9000));
  const valid = lines.join("\n");
  assert.deepEqual(verify([valid]), { attempt: "Reconnection attempt 1", inspectMs: 8200, socketUnavailableMs: 8000 });
  for (const invalid of [[lines.slice(1).join("\n")], [valid.replaceAll(id, "b".repeat(64))],
    [valid.replace(at(200), at(8300))], [valid.replace(at(8400), at(8200))],
    [lines.slice(0, 2).join("\n"), lines.slice(2).join("\n")],
    [valid + "\n[" + at(8500) + "] Container no longer exists."]]) {
    assert.throws(() => verify(invalid));
  }
});
const run = "synthetic-api-run";

test("Source Control proof distinguishes staged, unstaged and discarded edits in a one-file repository", async t => {
  const workspace = await mkdtemp("/private/tmp/dockair-test-git-");
  t.after(() => rm(workspace, { recursive: true, force: true }));
  const scm = await prepareSourceControl(workspace);
  await assert.rejects(prepareSourceControl(workspace), { code: "EEXIST" });
  const git = async args => (await execute("/usr/bin/git", ["-C", workspace, ...args], {
    env: { PATH: "/usr/bin:/bin", GIT_CONFIG_NOSYSTEM: "1", GIT_CONFIG_GLOBAL: "/dev/null" },
  })).stdout;
  const file = join(workspace, scm.file), edit = "fresh editor edit\n";
  const read = () => readFile(file, "utf8");
  const proof = phase => checkSourceControl(scm, phase, edit, git, read, read);
  await writeFile(file, edit);
  await writeFile(join(workspace, "unrelated"), "ignored\n");
  await assert.rejects(proof("staged"));
  await git(["add", "--all"]);
  assert.equal((await proof("staged")).index, edit);
  await assert.rejects(proof("unstaged"));
  await git(["reset", "--quiet", "HEAD", "--", scm.file]);
  assert.equal((await proof("unstaged")).index, scm.baseline);
  await writeFile(file, scm.baseline);
  await assert.rejects(proof("unstaged"));
});

test("debugger evidence joins the exact paused source and process with the resumed guest result", async () => {
  const source = await readFile(new URL("../../examples/devcontainers/node-debug/orders.cjs", import.meta.url), "utf8");
  const line = source.split("\n").findIndex(text => text.includes("const total = units * 7;")) + 1;
  const file = "/app/orders.cjs";
  const orderId = "12345678-1234-1234-1234-123456789012";
  const pid = 42, uid = 503, units = 19, total = units * 7;
  const debuggerResult = { file, line, pid, uid, units, orderId, total };
  const event = { challenge: orderId, debuggerResult };
  const ready = { pid, uid, port: 9229, address: "127.0.0.1" };
  const done = { pid, uid, platform: "linux", orderId, units, total };
  const proof = { event, ready, done, source, file, uid };
  assert.deepEqual(validateNodeDebugEvidence(proof), debuggerResult);
  for (const diff of [{ ready: { ...ready, address: "0.0.0.0" } }, { done: { ...done, pid: 41 } },
    { event: { ...event, debuggerResult: { ...debuggerResult, line: line + 1 } } }, { done: { ...done, total: 0 } },
    { done: { ...done, orderId: "stale" } }]) {
    assert.throws(() => validateNodeDebugEvidence({ ...proof, ...diff }));
  }
});

// Producer-shaped fifteen-minute evidence. Docker is explicitly fake; the real
// verifier still reads the JSONL, manifest and host files and invokes its client.
function evidence() {
  const entries = [];
  const add = (ms, event, fields = {}) => {
    entries.push({ at: at(ms), run, event, ...fields });
  };
  const operation = (ms, kind, round, elapsedMs = 1) => {
    add(ms, "start", { kind, round });
    add(ms + elapsedMs, "end", { kind, round, elapsedMs });
    return ms + elapsedMs;
  };
  add(0, "activation", { scheme: "vscode-remote", remote: "dev-container" });
  operation(1, "document.initialize", 0);
  const reconnectChecks = [];
  for (let round = 1; round <= 15; round++) {
    const start = 1000 + (round - 1) * 60_000;
    operation(start, "fs.writeFile", round);
    operation(start + 2, "fs.readFile", round);
    add(start + 4, "fs-round-ok", { round });
    const outage = [4, 6].includes(round);
    let time = operation(start, "document.open", round, outage ? 6200 : 1);
    time = operation(time + 1, "document.applyEdit", round);
    time = operation(time + 1, "document.save", round);
    add(time, "save-state", { round, saved: true, dirty: false, closed: false });
    time = operation(time + 1, "document.readBack", round);
    add(time + 1, "document-round-ok", { round });
    if (outage) reconnectChecks.push({
      apiRun: run, saveRound: round, execOnce: true,
      startedAt: at(start - 2000), inspectionStartedAt: at(start - 1900),
      gatewayReadyAt: at(start + 6100), completedAt: at(start + 6500),
    });
  }
  add(901_020, "completed");
  entries.sort((a, b) => Date.parse(a.at) - Date.parse(b.at));
  return { entries, reconnectChecks };
}

async function fixture(t, mutate = () => {}) {
  const directory = await mkdtemp("/private/tmp/dockair-ide-evidence-");
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, "dockair-workspace");
  const dockerWrapper = join(directory, "docker");
  await mkdir(workspace);
  const data = evidence();
  const session = {
    directory, workspace, dockerWrapper, remoteWorkspace: "/workspaces/dockair-workspace",
    containerID: "synthetic-api-guest", nativeStartedAt: at(-60_000),
    reconnectChecks: data.reconnectChecks,
  };
  mutate(data, session);
  for (const [filename, kind, event] of [
    [".dockair-api-fs.txt", "filesystem", "fs-round-ok"],
    [".dockair-api-document-" + run + ".txt", "document", "document-round-ok"],
  ]) {
    const round = data.entries.findLast(entry => entry.event === event)?.round ?? 15;
    await writeFile(join(workspace, filename), `${kind}:${run}:${round}:synthetic-content\n`);
  }
  const details = {
    Config: { Labels: { "devcontainer.local_folder": workspace } },
    State: { Running: true, StartedAt: at(-60_000) }, HostConfig: { Memory: 512 * 1024 * 1024 },
  };
  await writeFile(dockerWrapper, `#!${node}
const fs = require('node:fs');
const path = require('node:path');
const args = process.argv.slice(2);
if (args[0] === 'inspect') console.log(JSON.stringify([${JSON.stringify(details)}]));
else if (args[0] === 'exec' && args[1] === 'synthetic-api-guest' && args[2] === 'cat')
  process.stdout.write(fs.readFileSync(path.join(${JSON.stringify(workspace)}, path.basename(args[3]))));
else process.exitCode = 2;
`);
  await chmod(dockerWrapper, 0o700);
  const manifest = join(directory, "session.json");
  await writeFile(manifest, JSON.stringify(session));
  await writeFile(join(directory, "api-probe.jsonl"), data.entries.map(entry => JSON.stringify(entry)).join("\n") + "\n");
  return { manifest, workspace, dockerWrapper, verify: () => execute(node, [verifier, manifest, "--reconnect"], { timeout: 5000 }) };
}

test("complete synthetic recovery trace passes without setting manual editor flags", async t => {
  const f = await fixture(t);
  const result = await f.verify();
  assert.match(result.stdout, /devcontainers-ide-api-ok/);
  const session = JSON.parse(await readFile(f.manifest, "utf8"));
  assert.equal(session.apiProbeResults.length, 1);
  assert.equal(session.apiProbeResults[0].documents, 15);
  assert.equal(session.apiProbeResults[0].gatewayOutages, 2);
  assert.equal(session.editorReady, undefined);
});

const invalid = [
  ["missing operation starts", data => { data.entries = data.entries.filter(e => e.event !== "start"); }],
  ["unmatched operation start", data => { data.entries = data.entries.filter(e => !(e.event === "end" && e.kind === "fs.writeFile" && e.round === 1)); }],
  ["duplicate operation ends", data => { const index = data.entries.findIndex(e => e.event === "end"); data.entries.splice(index, 0, { ...data.entries[index] }); }],
  ["absent challenged successful round", data => { data.entries = data.entries.filter(e => !(["save-state", "document-round-ok"].includes(e.event) && e.round === 4)); }],
  ["duplicate recovery records", data => { data.reconnectChecks.push({ ...data.reconnectChecks[0] }); }],
  ["outage after its claimed successful save", data => { data.reconnectChecks[0].saveRound = 3; }],
  ["negative operation duration", data => { data.entries.find(e => e.event === "end").elapsedMs = -1; }],
  ["oversized operation duration", data => { data.entries.find(e => e.event === "end").elapsedMs = 30_001; }],
  ["missing operation duration", data => { delete data.entries.find(e => e.event === "end").elapsedMs; }],
  ["invalid operation timestamp", data => { data.entries.find(e => e.event === "end").at = "invalid"; }],
  ["completion padded beyond last successful round", data => { data.entries.find(e => e.event === "completed").at = at(2_000_000); }],
  ["dirty saved document", data => { data.entries.find(e => e.event === "save-state").dirty = true; }],
  ["closed saved document", data => { data.entries.find(e => e.event === "save-state").closed = true; }],
  ["success evidence from a different run", data => { data.entries.find(e => e.event === "fs-round-ok").run = "old-run"; }],
  ["latest remote activation is unfinished", data => { data.entries.push({ at: at(1_000_000), run: "new-run", event: "activation", scheme: "vscode-remote", remote: "dev-container" }); }],
];
for (const [name, mutate] of invalid) test(`rejects ${name}`, async t => {
  const f = await fixture(t, mutate);
  await assert.rejects(f.verify(), error => error.code === 1);
  assert.equal(JSON.parse(await readFile(f.manifest, "utf8")).apiProbeResults, undefined);
});

test("native identity checks remain enforced after log validation", async t => {
  const f = await fixture(t, (_data, session) => { session.nativeStartedAt = at(-120_000); });
  await assert.rejects(f.verify(), error => error.code === 1);
});

test("unrelated earlier runs cannot contaminate complete current evidence", async t => {
  const f = await fixture(t, data => {
    data.entries.unshift({ at: at(-1000), run: "older-run", event: "error", message: "previous failure" });
  });
  assert.match((await f.verify()).stdout, /devcontainers-ide-api-ok/);
});

test("host content must still match the final successful round", async t => {
  const f = await fixture(t);
  await writeFile(join(f.workspace, ".dockair-api-fs.txt"), "filesystem:old-run:15:stale\n");
  await assert.rejects(f.verify(), error => error.code === 1);
});

test("guest read-back must still match host content", async t => {
  const f = await fixture(t);
  const client = await readFile(f.dockerWrapper, "utf8");
  await writeFile(f.dockerWrapper, client.replace("process.stdout.write(fs.readFileSync", "process.stdout.write('wrong guest contents' + fs.readFileSync"));
  await assert.rejects(f.verify(), error => error.code === 1);
});

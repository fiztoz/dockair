import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { chmod, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { node, test, type TestContext } from "./test-harness.ts";

const execute = promisify(execFile);
const verifier = fileURLToPath(new URL("../../examples/devcontainers/verify-ide-api.mjs", import.meta.url));
const epoch = Date.parse("2026-10-07T00:00:00.000Z");
const at = (ms: number): string => new Date(epoch + ms).toISOString();
const run = "synthetic-api-run";
type EvidenceEntry = {
  at: string;
  run: string;
  event: string;
  kind?: string;
  round?: number;
  elapsedMs?: number;
  [key: string]: unknown;
};
type ReconnectCheck = {
  apiRun: string;
  saveRound: number;
  execOnce: boolean;
  startedAt: string;
  inspectionStartedAt: string;
  gatewayReadyAt: string;
  completedAt: string;
};
type EvidenceData = { entries: EvidenceEntry[]; reconnectChecks: ReconnectCheck[] };
type Session = {
  directory: string;
  workspace: string;
  dockerWrapper: string;
  remoteWorkspace: string;
  containerID: string;
  nativeStartedAt: string;
  reconnectChecks: ReconnectCheck[];
};

// Producer-shaped fifteen-minute evidence. Docker is explicitly fake; the real
// verifier still reads the JSONL, manifest and host files and invokes its client.
function evidence(): EvidenceData {
  const entries: EvidenceEntry[] = [];
  const add = (ms: number, event: string, fields: Record<string, unknown> = {}): void => {
    entries.push({ at: at(ms), run, event, ...fields });
  };
  const operation = (ms: number, kind: string, round: number, elapsedMs = 1): number => {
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

async function fixture(t: TestContext, mutate: (data: EvidenceData, session: Session) => void = () => {}) {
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

const invalid: Array<[string, (data: EvidenceData) => void]> = [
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

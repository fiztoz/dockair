import assert from "node:assert/strict";

// Use Dev Containers' resolver log, independently of the control client's inspect.
// Both commands must belong to the same resolver attempt in the same window log.
export function verifyResolverInspection(logs, wrapper, container, outage, firstSave, secondSave) {
  const stop = Date.parse(outage.startedAt), absent = Date.parse(outage.inspectionStartedAt);
  const restart = Date.parse(outage.gatewayStartRequestedAt), saved = Date.parse(secondSave);
  const ready = Date.parse(outage.gatewayReadyAt), complete = Date.parse(outage.completedAt);
  assert.ok(Date.parse(firstSave) <= stop && stop <= absent && absent < restart
    && restart <= ready && ready <= complete && complete <= saved);
  const command = "Run: " + wrapper + " inspect --type container " + container;
  let receipt;
  for (const log of logs) {
    let attempt, inspectStarted, inspectEnded;
    for (const line of log.split("\n")) {
      const match = /^\[([^\]]+)\] (.*)$/.exec(line);
      if (!match) continue;
      const at = Date.parse(match[1]);
      if (!(at >= stop && at <= saved)) continue;
      const message = match[2].replace(/^Stop \(\d+ ms\): /, "Stop: ");
      if (message.includes("Container no longer exists")) assert.fail("Dev Containers reported the live workspace missing");
      if (/^Start: Reconnection attempt \d+$/.test(message)) {
        attempt = message.slice("Start: ".length);
        inspectStarted = inspectEnded = undefined;
      } else if (attempt && message === "Start: " + command && at < restart) {
        inspectStarted = at;
      } else if (attempt && inspectStarted !== undefined && at >= restart && message === "Stop: " + command) {
        inspectEnded = at;
      } else if (attempt && message === "Stop: " + attempt) {
        if (inspectEnded !== undefined) receipt ??= { attempt, inspectMs: inspectEnded - inspectStarted,
          socketUnavailableMs: restart - Math.max(absent, inspectStarted) };
        attempt = undefined;
      }
    }
  }
  assert.ok(receipt, "The editor resolver did not inspect the workspace container across the missing socket");
  return receipt;
}

export function validateNodeDebugEvidence({ event, ready, done, source, file, uid }) {
  const line = source.split("\n").findIndex(text => text.includes("const total = units * 7;")) + 1;
  assert.ok(line > 0, "debugger breakpoint must belong to the workload source");
  assert.match(event.challenge, /^[a-f\d]{8}-[a-f\d]{4}-[a-f\d]{4}-[a-f\d]{4}-[a-f\d]{12}$/i);
  assert.ok(Number.isInteger(ready.pid) && ready.pid > 0);
  assert.ok(Number.isSafeInteger(uid) && uid >= 0);
  assert.deepEqual(ready, { pid: ready.pid, uid, address: "127.0.0.1", port: 9229 });
  const units = 1 + Number.parseInt(event.challenge.slice(0, 2), 16);
  const expected = { file, line, pid: ready.pid, uid, units, orderId: event.challenge, total: units * 7 };
  assert.deepEqual(event.debuggerResult, expected);
  assert.deepEqual(done, { orderId: event.challenge, units, total: expected.total, pid: ready.pid, uid, platform: "linux" });
  return expected;
}

// Validate producer-shaped evidence before any live Docker/content checks. This
// is a bounded responsiveness check, never a manual editor-ready certification.
export function validateAPIEvidence(entries, checks = [], { recovery = false } = {}) {
  const timestamp = entry => {
    assert.equal(typeof entry.at, "string", "evidence needs a timestamp");
    const value = Date.parse(entry.at);
    assert.ok(Number.isFinite(value), "invalid evidence timestamp");
    return value;
  };
  const activation = entries.findLast(entry => entry.event === "activation" && entry.scheme === "vscode-remote");
  assert.ok(activation, "launch the prepared API-probe client and wait for remote activation");
  assert.equal(activation.remote, "dev-container");
  assert.ok(typeof activation.run === "string" && activation.run.length > 0);
  const run = entries.filter(entry => entry.run === activation.run);
  assert.equal(run.filter(entry => entry.event === "activation").length, 1, "run IDs must not be reused");
  assert.ok(!run.some(entry => ["failed", "error"].includes(entry.event)), "the API probe recorded a failure");
  const completions = run.filter(entry => entry.event === "completed");
  assert.equal(completions.length, 1, "wait for one complete fifteen-minute API probe");
  const completed = completions[0];
  const begin = timestamp(activation);
  const finish = timestamp(completed);
  const elapsedMs = finish - begin;
  assert.ok(elapsedMs >= 900_000, "the measured run must last at least fifteen minutes");
  let previousTime = begin;
  for (const entry of run) {
    const time = timestamp(entry);
    assert.ok(time >= previousTime, "run evidence must be chronological");
    previousTime = time;
    if (["start", "end", "save-state", "document-round-ok", "fs-round-ok"].includes(entry.event)) {
      assert.ok(time <= finish, "successful work cannot occur after completion");
    }
  }

  const kinds = ["document.initialize", "document.open", "document.applyEdit", "document.save", "document.readBack", "fs.writeFile", "fs.readFile"];
  const operations = new Map();
  const key = entry => entry.kind + ":" + entry.round;
  for (const entry of run.filter(entry => ["start", "end"].includes(entry.event))) {
    assert.ok(kinds.includes(entry.kind), "unknown API operation");
    assert.ok(Number.isInteger(entry.round) && (entry.kind === "document.initialize" ? entry.round === 0 : entry.round > 0));
    if (entry.event === "start") {
      assert.ok(!operations.has(key(entry)), "duplicate operation start");
      operations.set(key(entry), { start: entry });
    } else {
      const operation = operations.get(key(entry));
      assert.ok(operation && !operation.end, "operation end needs exactly one preceding start");
      assert.ok(Number.isFinite(entry.elapsedMs) && entry.elapsedMs >= 0 && entry.elapsedMs <= 30_000,
        "a missing, invalid or delayed operation cannot certify responsiveness");
      assert.ok(timestamp(entry) - timestamp(operation.start) <= 30_000, "operation wall time exceeded thirty seconds");
      operation.end = entry;
    }
  }
  assert.ok([...operations.values()].every(operation => operation.end), "every started operation must complete");
  const initialize = operations.get("document.initialize:0");
  assert.ok(initialize?.end, "document initialization must complete");
  const documents = run.filter(entry => entry.event === "document-round-ok");
  const files = run.filter(entry => entry.event === "fs-round-ok");
  const states = run.filter(entry => entry.event === "save-state");
  assert.equal(states.length, documents.length, "every document round needs one save state");
  for (const [rounds, order] of [
    [files, ["fs.writeFile", "fs.readFile"]],
    [documents, ["document.open", "document.applyEdit", "document.save", "document.readBack"]],
  ]) {
    assert.ok(rounds.length >= 6, "need at least six successful rounds of each kind");
    let lastRound = order[0] === "document.open" ? timestamp(initialize.end) : begin;
    for (const [index, round] of rounds.entries()) {
      assert.equal(round.round, index + 1, "successful rounds must be unique and contiguous from round one");
      let lastOperation = lastRound;
      for (const kind of order) {
        const operation = operations.get(kind + ":" + round.round);
        assert.ok(operation?.end, "successful round is missing an operation");
        assert.ok(timestamp(operation.start) >= lastOperation, "round operations must run in producer order");
        if (kind === order[0]) {
          assert.ok(timestamp(operation.start) - lastRound <= 90_000, "round cadence stalled beyond ninety seconds");
        }
        lastOperation = timestamp(operation.end);
      }
      assert.ok(timestamp(round) >= lastOperation, "round success must follow its read-back");
      if (order[0] === "document.open") {
        const matching = states.filter(state => state.round === round.round);
        assert.equal(matching.length, 1, "successful document round needs a unique save state");
        const state = matching[0];
        assert.ok(state.saved === true && state.dirty === false && state.closed === false, "saved document must remain open and clean");
        assert.ok(timestamp(state) >= timestamp(operations.get("document.save:" + round.round).end)
          && timestamp(state) <= timestamp(operations.get("document.readBack:" + round.round).start), "save-state must belong to the completed save");
      }
      lastRound = timestamp(round);
    }
    assert.ok(finish - lastRound <= 90_000, "completion cannot pad a stale successful round into a soak");
  }
  for (const { start } of operations.values()) {
    if (start.kind === "document.initialize") continue;
    const rounds = start.kind.startsWith("document.") ? documents : files;
    assert.ok(rounds.some(round => round.round === start.round), "each operation needs a successful round");
  }

  const restarts = checks.filter(check => check.apiRun === activation.run);
  const rounds = new Set();
  let previousRestartEnd = begin;
  for (const check of restarts) {
    const times = [check.startedAt, check.inspectionStartedAt, check.gatewayReadyAt, check.completedAt].map(at => timestamp({ at }));
    assert.ok(check.execOnce === true && Number.isInteger(check.saveRound) && check.saveRound > 0, "invalid outage proof");
    assert.ok(!rounds.has(check.saveRound), "outages must challenge distinct fresh rounds");
    rounds.add(check.saveRound);
    assert.ok(times[0] >= previousRestartEnd && times[1] >= times[0] && times[2] - times[1] >= 8000
      && times[3] >= times[2] && times[3] <= finish, "outages must be ordered, disjoint eight-second gaps within the API run");
    previousRestartEnd = times[3];
    const saved = documents.find(round => round.round === check.saveRound);
    assert.ok(saved && timestamp(saved) >= times[2], "the challenged round must save and read back after recovery");
    assert.ok([...operations.values()].some(({ start, end }) => start.round === check.saveRound && start.kind.startsWith("document.")
      && timestamp(start) >= times[1] && timestamp(start) < times[2] && timestamp(end) >= times[2]),
    "a fresh document API call must actually wait across each outage");
  }
  if (recovery) assert.ok(restarts.length >= 2, "replay at least two timed gateway outages during the same API run");
  return { activation, run, completed, elapsedMs, documents, files, restarts };
}

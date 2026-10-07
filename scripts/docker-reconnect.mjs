#!/usr/bin/env node
// Keep Dev Containers from mistaking a brief local gateway outage for removal.
import { spawn } from "node:child_process";
import { createConnection } from "node:net";
import { setTimeout as delay } from "node:timers/promises";

const args = process.argv.slice(2);
const binary = process.env.DOCKAIR_DOCKER_BIN ?? "docker";
const host = process.env.DOCKER_HOST ?? "";
const inspection = args[0] === "inspect" || (args[0] === "container" && args[1] === "inspect");
const execution = args[0] === "exec" || (args[0] === "container" && args[1] === "exec");
const valueOptions = new Set(["--format", "-f", "--type", "--user", "-u", "--env", "-e", "--env-file", "--workdir", "-w", "--detach-keys"]);
let override = false;
// Stop at the inspected object/exec target: a guest's `sh -c` is not a Docker
// context override. Docker value options before that target consume one argument.
for (let index = args[0] === "container" ? 2 : 1; index < args.length; index++) {
  const arg = args[index];
  if (!arg.startsWith("-") || arg === "--") break;
  if (/^(-H|--host(?:=|$)|-c|--context(?:=|$))/.test(arg)) { override = true; break; }
  if (valueOptions.has(arg)) index++;
}
const local = host.startsWith("unix:///") && !process.env.DOCKER_CONTEXT && !override;
const retry = inspection && local;
const deadline = performance.now() + 30_000;
const controller = new AbortController();
let child;
let interrupted;
const handlers = new Map(["SIGINT", "SIGTERM", "SIGHUP"].map(signal => [signal, () => {
  interrupted = signal;
  controller.abort();
  child?.kill(signal);
}]));
for (const [signal, handler] of handlers) process.on(signal, handler);

// Exec may start a command with side effects. Wait for the transport before
// its first attempt, then delegate exactly once, even if it subsequently fails.
async function waitForSocket() {
  while (!interrupted && performance.now() < deadline) {
    const code = await new Promise(resolve => {
      const socket = createConnection({ path: host.slice("unix://".length) });
      const abort = () => socket.destroy();
      controller.signal.addEventListener("abort", abort, { once: true });
      const finish = code => {
        controller.signal.removeEventListener("abort", abort);
        socket.destroy();
        resolve(code);
      };
      socket.once("connect", () => finish(null));
      socket.once("error", error => finish(error.code));
      socket.once("close", () => finish("CLOSED"));
      socket.setTimeout(Math.max(1, deadline - performance.now()), () => finish("TIMEOUT"));
    });
    if (!["ENOENT", "ECONNREFUSED"].includes(code) || interrupted) return;
    await delay(Math.min(250, Math.max(0, deadline - performance.now())), undefined, { signal: controller.signal });
  }
}

function run() {
  return new Promise(resolve => {
    const output = [[], []];
    let bytes = 0;
    let overflow = false;
    child = spawn(binary, args, { stdio: retry ? ["inherit", "pipe", "pipe"] : "inherit" });
    if (retry) {
      for (const [index, stream] of [child.stdout, child.stderr].entries()) stream.on("data", data => {
        bytes += data.length;
        if (bytes <= 16 * 1024 * 1024) output[index].push(data);
        else { overflow = true; child.kill("SIGKILL"); }
      });
    }
    child.once("error", error => resolve({ code: 127, stderr: Buffer.from(error.message + "\n"), stdout: Buffer.alloc(0) }));
    child.once("close", (code, signal) => resolve({
      code, signal, stdout: Buffer.concat(output[0]),
      stderr: overflow ? Buffer.from("Docker inspection output exceeds 16 MiB\n") : Buffer.concat(output[1]),
      overflow,
    }));
  });
}

let result;
try {
  if (execution && local) await waitForSocket();
  if (interrupted) throw new Error("interrupted");
  do {
    result = await run();
    // Match the selected Unix transport, not API errors, permissions or exec failures.
    const text = result.stderr.toString();
    const unavailable = text.includes(host) && /dial unix [^\n]+: connect: (?:no such file or directory|connection refused)(?:\n|$)/.test(text);
    if (!retry || result.code === 0 || result.overflow || !unavailable || interrupted || performance.now() >= deadline) break;
    await delay(Math.min(250, Math.max(0, deadline - performance.now())), undefined, { signal: controller.signal });
  } while (!interrupted && performance.now() < deadline);
} catch (error) {
  if (!interrupted) throw error;
}
for (const [signal, handler] of handlers) process.removeListener(signal, handler);
if (interrupted || result?.signal && !result.overflow) process.kill(process.pid, interrupted ?? result.signal);
else {
  if (result?.stdout.length) process.stdout.write(result.stdout);
  if (result?.stderr.length) process.stderr.write(result.stderr);
  process.exitCode = result?.overflow ? 1 : result?.code ?? 1;
}

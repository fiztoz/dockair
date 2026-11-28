import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { lookup } from "node:dns/promises";
import { lstat, readFile, writeFile } from "node:fs/promises";
import { isIPv4 } from "node:net";
import { join } from "node:path";
import { promisify } from "node:util";
import { spawnWatch, terminateWatch, waitFor } from "../compose-watch/verify-lib.mjs";

// The Swift native fixture owns the socket, Docker client, project and checkout.
const [root, project, binary, domain, requestedPort, mode] = process.argv.slice(2);
assert.match(root, /^\/private\/tmp\/dockair-test-[a-f0-9]{12}$/);
assert.match(project, /^hostdns-[a-f0-9]{12}$/);
assert.equal(await readFile(join(root, "host-dns-project"), "utf8"), project);
assert.match(domain, /^[a-z0-9](?:[a-z0-9-]{0,50}[a-z0-9])?\.test$/);
assert.ok(["direct", "system"].includes(mode));
const socket = join(root, "docker.sock");
assert.equal(process.env.DOCKER_HOST, "unix://" + socket);
assert.equal(process.env.DOCKER_CONFIG, join(root, "client"));
if (mode === "system") {
  assert.match(requestedPort, /^[1-9][0-9]{0,4}$/);
  assert.ok(Number(requestedPort) < 65536);
  // Check the exact split resolver before asking macOS for the unique name.
  const config = (await readFile("/etc/resolver/" + domain, "utf8")).split("\n")
    .map(x => x.split("#")[0].trim()).filter(Boolean).map(x => x.split(/\s+/).join(" "));
  assert.deepEqual(config.filter(x => x.startsWith("nameserver ")), ["nameserver 127.0.0.1"]);
  assert.deepEqual(config.filter(x => x.startsWith("port ")), ["port " + requestedPort]);
} else {
  assert.equal(requestedPort, "0");
}

const run = promisify(execFile);
const cmd = async (exe, args, timeout = 15_000) =>
  (await run(exe, args, { cwd: root, timeout, maxBuffer: 256 * 1024 })).stdout.trim();
const yaml = join(root, "compose.yaml");
const composeArgs = ["-f", yaml, "-p", project];
const dockair = (...args) => cmd(binary, ["compose", "--socket", socket, ...composeArgs, ...args], 90_000);
const dockerCompose = (...args) => cmd("docker", ["compose", ...composeArgs, ...args], 90_000);
const container = project + "-web-1";
const fqdn = "web." + project + "." + domain;
const processOptions = { cwd: root, env: process.env, executable: binary };
const dns = spawnWatch(["host-dns", "serve", "--socket", socket, "--domain", domain, "--port", requestedPort], processOptions);
const abort = new AbortController();
dns.child.once("exit", (code, signal) => abort.abort(new Error("host-dns exited: " + (signal ?? code))));
const onSignal = () => abort.abort(new Error("host DNS verifier interrupted"));
process.once("SIGINT", onSignal);
process.once("SIGTERM", onSignal);
let port;
let activeCompose;

async function answer(name, state, addresses, tcp = false) {
  // Node's system lookup and curl below are independent from these direct wire queries.
  const output = await cmd("/usr/bin/dig", [
    "@127.0.0.1", "-p", port, name + ".", "A", tcp ? "+tcp" : "+notcp", "+noall", "+comments", "+answer", "+time=2", "+tries=1",
  ], 5000);
  assert.match(output, new RegExp("status: " + state + ","));
  const records = output.split("\n").filter(x => !x.startsWith(";") && x.trim())
    .map(x => x.trim().split(/\s+/)).filter(fields => fields[3] === "A").map(fields => fields[4]);
  assert.deepEqual(records.sort(), [...addresses].sort());
}

async function expectDNS(name, status, addresses, tcp = false) {
  await waitFor(async () => { await answer(name, status, addresses, tcp); return true; },
    { label: name + " " + status, timeoutMs: 15_000, signal: abort.signal });
}

async function http(host) {
  return cmd("/usr/bin/curl", ["--noproxy", "*", "--fail", "--silent", "--show-error", "--max-time", "5", "http://" + host + ":8080/"]);
}

async function writeProject(content) {
  await writeFile(yaml, `services:
  web:
    image: python:3.12-alpine
    pull_policy: never
    cpus: 1
    mem_limit: 256m
    command: [sh, -ec, 'mkdir -p /tmp/site && echo ${content} > /tmp/site/index.html && exec python3 -m http.server 8080 --directory /tmp/site']
    healthcheck:
      test: [CMD, wget, -q, -O, /dev/null, http://127.0.0.1:8080/]
      interval: 1s
      timeout: 2s
      retries: 12
    networks:
      default:
        aliases: [guest-only]
`);
}

async function verifyRunning(labelPrefix, body) {
  const [data] = JSON.parse(await cmd("docker", ["inspect", container]));
  assert.equal(data.Config.Labels[labelPrefix + ".project"], project);
  assert.equal(data.Config.Labels[labelPrefix + ".service"], "web");
  assert.equal(data.State.Health.Status, "healthy");
  assert.deepEqual(Object.keys(data.HostConfig.PortBindings ?? {}), []);
  const network = data.NetworkSettings.Networks[project + "_default"];
  assert.ok(network.Aliases.includes("guest-only"));
  const ip = network.IPAddress;
  assert.ok(isIPv4(ip));
  await expectDNS(fqdn, "NOERROR", [ip]);
  await expectDNS(fqdn, "NOERROR", [ip], true);
  await expectDNS(container + "." + domain, "NOERROR", [ip]);
  await expectDNS("guest-only." + project + "." + domain, "NXDOMAIN", []);
  await expectDNS("guest-only." + domain, "NXDOMAIN", []);
  await expectDNS("web.unrelated." + domain, "NXDOMAIN", []);
  assert.equal(await http(ip), body);
  if (mode === "system") {
    const addresses = await lookup(fqdn, { family: 4, all: true });
    assert.deepEqual([...new Set(addresses.map(x => x.address))], [ip]);
    assert.equal(await http(fqdn), body);
    console.log("macOS getaddrinfo and curl http://" + fqdn + ":8080/ reached " + ip);
  }
  console.log(labelPrefix + " UDP/TCP and container name resolved to " + ip + "; HTTP 8080 served " + body + "; container " + data.Id);
  return data.Id;
}

try {
  assert.ok(await dns.spawned);
  await waitFor(() => {
    port = /Host DNS ready: 127\.0\.0\.1:(\d+)/.exec(dns.log.text())?.[1];
    return Boolean(port);
  }, { label: "loopback host DNS listener", timeoutMs: 10_000, signal: abort.signal });
  if (mode === "system") assert.equal(port, requestedPort);
  await expectDNS(fqdn, "NXDOMAIN", []);
  await writeProject("dockair-fresh");
  activeCompose = dockair;
  await dockair("up", "-d", "--wait");
  const first = await verifyRunning("com.dockair.compose", "dockair-fresh");
  await cmd("docker", ["stop", "-t", "1", container]);
  await expectDNS(fqdn, "NXDOMAIN", []);
  await dockair("down");
  await expectDNS(container + "." + domain, "NXDOMAIN", []);
  console.log("stopped and removed workloads return NXDOMAIN");
  await writeProject("docker-recreated");
  activeCompose = dockerCompose;
  await dockerCompose("up", "-d", "--wait", "--pull", "never");
  assert.notEqual(await verifyRunning("com.docker.compose", "docker-recreated"), first);
  await dockerCompose("down");
  activeCompose = undefined;
  await expectDNS(fqdn, "NXDOMAIN", [], true);
  if (mode === "system") {
    await waitFor(async () => {
      try { await lookup(fqdn, { family: 4 }); }
      catch (error) { if (error.code === "ENOTFOUND") return true; throw error; }
      return false;
    }, { label: "macOS removal of the service name", timeoutMs: 30_000, signal: abort.signal });
    console.log("macOS getaddrinfo returned ENOTFOUND after the final Compose down");
  }
  console.log("the same host resolver followed recreation and responded NXDOMAIN after final down");
} catch (error) {
  console.error(dns.log.text());
  throw error;
} finally {
  try {
    if (activeCompose) await activeCompose("down");
  } finally {
    await terminateWatch(dns.child);
    process.removeListener("SIGINT", onSignal);
    process.removeListener("SIGTERM", onSignal);
  }
}

if (mode === "direct") {
  // Exercise the end-user daemon launcher after freeing the companion listener's port.
  const directory = join(root, "daemon");
  const daemonSocket = join(directory, "docker.sock");
  const zone = project + ".test";
  const daemon = async (action, ...options) =>
    (await run(binary, [action, "--data-dir", directory, ...options], {
      cwd: root, timeout: 20_000, env: { ...process.env, DOCKAIR_DEFAULT_NETWORK_ANCHOR: "0" },
    })).stdout.trim();
  const args = ["--host-dns-domain", zone, "--host-dns-port"];
  try {
    await daemon("start", ...args, port);
    assert.ok((await daemon("status")).includes("Host DNS: " + zone + " on 127.0.0.1:" + port));
    const endpoint = async path => JSON.parse(await cmd("/usr/bin/curl", [
      "--noproxy", "*", "--fail", "--silent", "--max-time", "4", "--unix-socket", daemonSocket, "http://localhost" + path,
    ]));
    const status = await endpoint("/dockair/status");
    assert.deepEqual(status.hostDNS, { domain: zone, port: Number(port) });
    assert.equal(status.defaultNetworkAnchor, "disabled");
    assert.deepEqual(await endpoint("/dockair/host-dns?service=unassigned&project=missing"), []);
    await answer("unassigned.missing." + zone, "NXDOMAIN", []);
    assert.match(await daemon("start", ...args, port), /already running/i);
    const different = String(Number(port) === 65535 ? Number(port) - 1 : Number(port) + 1);
    await assert.rejects(daemon("start", ...args, different), error =>
      error.code !== 0 && error.stderr.includes("different host DNS settings"));
    console.log("private daemon status, on-socket lookup, UDP and idempotent start verified on 127.0.0.1:" + port);
  } finally {
    if (await lstat(daemonSocket).then(x => x.isSocket(), err => { if (err.code === "ENOENT") return false; throw err; })) {
      await daemon("stop");
    }
  }
  await assert.rejects(lstat(daemonSocket), { code: "ENOENT" });
}

import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { writeFile } from "node:fs/promises";
import { isIPv4 } from "node:net";
import { isAbsolute, join } from "node:path";
import { promisify } from "node:util";
import { assertDockairStatus, uniqueProject, validateVerifyRoot } from "../compose-watch/verify-lib.mjs";

const fixture = validateVerifyRoot(process.env, "compose-extra-hosts");
await assertDockairStatus(fixture);
const [client, binary] = process.argv.slice(2);
assert.ok((client === "docker" && !binary) || (client === "dockair" && isAbsolute(binary)));
const project = uniqueProject("dockair-hosts");
const file = join(fixture.root, "compose.json");
const label = (client === "dockair" ? "com.dockair" : "com.docker") + ".compose.project";
const execute = promisify(execFile);
async function run(program, args) {
  return (await execute(program, args, { cwd: fixture.root, timeout: 90_000, maxBuffer: 512 * 1024 })).stdout.trim();
}
const docker = (...args) => run("docker", args);
const compose = (...args) => run(binary ?? "docker", [
  "compose", ...(binary ? ["--socket", fixture.socket] : []), "-p", project, "-f", file, ...args,
]);
const markers = { app: randomUUID(), peer: randomUUID() };
function server(marker) {
  return {
    image: "python:3.12-alpine",
    pull_policy: "never",
    command: ["python", "-c", [
      "import os, pathlib, http.server",
      "os.chdir('/tmp')",
      "pathlib.Path('marker').write_text(" + JSON.stringify(marker) + ")",
      "http.server.ThreadingHTTPServer(('', 18080), http.server.SimpleHTTPRequestHandler).serve_forever()",
    ].join("\n")],
    healthcheck: {
      test: ["CMD", "python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:18080/marker', timeout=2).read()"],
      interval: "1s", timeout: "3s", retries: 30,
    },
  };
}
async function writeProject(entries) {
  const app = server(markers.app);
  if (entries) app.extra_hosts = entries;
  await writeFile(file, JSON.stringify({ services: { app, peer: server(markers.peer) } }));
}
async function inspect(service) {
  const [record] = JSON.parse(await docker("inspect", project + "-" + service + "-1"));
  assert.equal(record.Config.Labels[label], project);
  assert.equal(record.State.Health.Status, "healthy");
  return record;
}

const readGuest = [
  "import http.client, json, socket, struct",
  "def addresses(host, family):",
  "    return sorted({r[4][0] for r in socket.getaddrinfo(host, None, family, socket.SOCK_STREAM)})",
  "with open('/proc/net/route') as routes:",
  "    default = next(line.split()[2] for line in routes if line.split()[1] == '00000000')",
  "gateway = socket.inet_ntoa(struct.pack('<I', int(default, 16)))",
  "http = http.client.HTTPConnection('mock-api.test', 18080, timeout=4)",
  "http.request('GET', '/marker')",
  "res = http.getresponse()",
  "assert res.status == 200, res.status",
  "print(json.dumps(dict(gateway=gateway, mac=addresses('mac.test', socket.AF_INET),",
  "    ipv4=addresses('dual.test', socket.AF_INET), ipv6=addresses('dual.test', socket.AF_INET6),",
  "    mock=addresses('mock-api.test', socket.AF_INET), marker=res.read().decode())))",
].join("\n");

async function check(service, mockIP, expectedMarker) {
  const observed = JSON.parse(await docker("exec", "--user", "nobody", service.Id, "python", "-c", readGuest));
  assert.ok(isIPv4(observed.gateway));
  assert.equal(observed.gateway, service.NetworkSettings.Networks[project + "_default"].Gateway);
  assert.deepEqual(observed.mac, [observed.gateway]);
  assert.deepEqual(observed.ipv4, ["127.0.0.1"]);
  assert.deepEqual(observed.ipv6, ["::1"]);
  assert.deepEqual(observed.mock, [mockIP]);
  assert.equal(observed.marker, expectedMarker);
  assert.deepEqual(service.HostConfig.ExtraHosts, [
    "dual.test:127.0.0.1", "dual.test:::1", "mac.test:host-gateway", "mock-api.test:" + mockIP,
  ]);
  return observed.gateway;
}

assert.equal(await docker("ps", "-aq"), "");
await writeProject();
try {
  await compose("up", "-d", "--wait", "peer");
  const peer = await inspect("peer");
  const peerIP = peer.NetworkSettings.Networks[project + "_default"].IPAddress;
  assert.ok(isIPv4(peerIP));

  const records = ip => ({
    "mock-api.test": ip, "mac.test": "host-gateway", "dual.test": ["127.0.0.1", "::1"],
  });
  await writeProject(records(peerIP));
  await compose("up", "-d", "--wait");
  const app = await inspect("app");
  const gateway = await check(app, peerIP, markers.peer);
  assert.deepEqual(peer.HostConfig.ExtraHosts ?? [], []);
  const peerHosts = await docker("exec", peer.Id, "cat", "/etc/hosts");
  assert.doesNotMatch(peerHosts, /\b(?:mac|dual|mock-api)\.test\b/);

  await writeProject(["mac.test=host-gateway", "dual.test=[::1]", "dual.test:127.0.0.1", "mock-api.test=" + peerIP]);
  await compose("up", "-d", "--wait");
  assert.equal((await inspect("app")).Id, app.Id, "equivalent short and mapping forms must reuse the running guest");

  await writeProject(records("127.0.0.1"));
  await compose("up", "-d", "--wait");
  const replacement = await inspect("app");
  assert.notEqual(replacement.Id, app.Id);
  assert.equal((await inspect("peer")).Id, peer.Id);
  await check(replacement, "127.0.0.1", markers.app);
  console.log(JSON.stringify({ client, project, gateway, peerIP, app: app.Id, replacement: replacement.Id, peer: peer.Id }));
} finally {
  try {
    await compose("down", "--volumes");
  } catch (error) {
    // A parser regression may reject the project during cleanup. Remove just the tested
    // field and repeat down over the same project and resource names before reporting it.
    await writeProject();
    await compose("down", "--volumes");
    throw error;
  }
  assert.equal(await docker("ps", "-aq"), "");
  assert.equal(await docker("network", "ls", "-q", "--filter", "label=" + label + "=" + project), "");
}
console.log("compose-extra-hosts-ok client=" + client);

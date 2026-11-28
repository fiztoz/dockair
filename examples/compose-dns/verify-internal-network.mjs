import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { lookup } from "node:dns/promises";
import { writeFile } from "node:fs/promises";
import { BlockList, connect, isIPv4 } from "node:net";
import { join } from "node:path";
import { promisify } from "node:util";
import { assertDockairStatus, uniqueProject, validateVerifyRoot } from "../compose-watch/verify-lib.mjs";

const fixture = validateVerifyRoot(process.env, "compose-internal-network");
await assertDockairStatus(fixture);
const [binary, probe] = process.argv.slice(2);
assert.ok(probe === "local" || probe === "registry");
const project = uniqueProject("dockair-internal");
const file = join(fixture.root, "compose.json");
const inside = project + "_a_internal";
const outside = project + "_z_routed";
const projectLabel = "com.dockair.compose.project";
const port = 18080;
const exec = promisify(execFile);
const run = async (program, args, timeout = 45_000) => (await exec(program, args, { timeout })).stdout.trim();
const docker = (...args) => run("docker", args);
const compose = (...args) => run(binary, ["compose", "--socket", fixture.socket, "-p", project, "-f", file, ...args], 150_000);
const marker = Object.fromEntries(["isolated", "dual", "endpoint"].map(s => [s, randomUUID()]));
function service(name, networks) {
  const main = [
    "import http.server, os, pathlib",
    "os.chdir('/tmp')",
    "pathlib.Path('marker').write_text(" + JSON.stringify(marker[name]) + ")",
    "http.server.ThreadingHTTPServer(('', " + port + "), http.server.SimpleHTTPRequestHandler).serve_forever()",
  ].join("\n");
  return {
    image: "python:3.12-alpine", pull_policy: "never", mem_limit: "256m", networks,
    ...(name === "endpoint" ? {} : { ports: [{ target: port, published: "0", host_ip: "127.0.0.1" }] }),
    command: ["python", "-c", main],
    healthcheck: { test: ["CMD", "python", "-c", "import http.client; c=http.client.HTTPConnection('127.0.0.1'," + port
      + ",timeout=2); c.request('GET','/marker'); assert c.getresponse().read().decode()==" + JSON.stringify(marker[name])],
    interval: "1s", timeout: "3s", retries: 30 },
  };
}
await writeFile(file, JSON.stringify({
  services: {
    isolated: service("isolated", { a_internal: { aliases: ["private-client"] } }),
    // The requested Docker primary and highest-priority gateway are internal. The VM needs NAT first for egress.
    dual: service("dual", { a_internal: { priority: 100, gw_priority: 10, aliases: ["private-peer"] }, z_routed: {} }),
    endpoint: service("endpoint", { z_routed: {} }),
  },
  networks: { a_internal: { internal: true }, z_routed: {} },
}));

async function inspect(serviceName) {
  const [info] = JSON.parse(await docker("inspect", project + "-" + serviceName + "-1"));
  assert.equal(info.Config.Labels[projectLabel], project);
  assert.equal(info.State.Health.Status, "healthy");
  return info;
}
const guest = async (id, code, ...args) => JSON.parse(await docker("exec", "--user", "nobody", id, "python", "-c", code, ...args));
const http = [
  "import http.client, json, socket, sys",
  "host, port = sys.argv[1:]",
  "addresses = sorted({r[4][0] for r in socket.getaddrinfo(host, int(port), socket.AF_INET, socket.SOCK_STREAM)})",
  "c = http.client.HTTPConnection(host, int(port), timeout=4)",
  "c.request('GET', '/marker'); r = c.getresponse(); assert r.status == 200, r.status",
  "print(json.dumps([addresses, r.read().decode()]))",
].join("\n");
const tcp = [
  "import errno, json, socket, sys",
  "with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:",
  "    s.settimeout(3)",
  "    try: s.connect((sys.argv[1], int(sys.argv[2]))); result = 'connected'",
  "    except TimeoutError: result = 'ETIMEDOUT'",
  "    except OSError as e: result = errno.errorcode.get(e.errno, str(e.errno))",
  "print(json.dumps(result))",
].join("\n");
const dns = [
  "import json, secrets, socket, struct, sys",
  "servers = [row.split()[1] for row in open('/etc/resolv.conf') if row.split()[:1] == ['nameserver']]",
  "assert len(servers) == 1, servers",
  "name = sys.argv[1].rstrip('.')",
  "qname = b''.join(bytes([len(label)]) + label.encode('ascii') for label in name.split('.')) + bytes(1)",
  "question = qname + struct.pack('!HH', 1, 1)",
  "tx = secrets.randbits(16)",
  "query = struct.pack('!6H', tx, 0x0100, 1, 0, 0, 0) + question",
  "with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:",
  "    s.settimeout(6)",
  "    try: s.connect((servers[0], 53)); s.send(query); data = s.recv(8192)",
  "    except OSError as e: print(json.dumps({'helper':servers[0], 'transport':type(e).__name__, 'errno':e.errno})); sys.exit(0)",
  "ident, flags, count, answers, _, _ = struct.unpack_from('!6H', data)",
  "assert ident == tx and flags & 0x8000 and not flags & 0x0200 and count == 1",
  "assert data[12:12+len(question)].lower() == question.lower()",
  "print(json.dumps({'helper':servers[0], 'rcode':flags & 15, 'answers':answers}))",
].join("\n");
const resolveIPv4 = [
  "import json, socket, sys",
  "try: result = sorted({r[4][0] for r in socket.getaddrinfo(sys.argv[1]+'.', 443, socket.AF_INET, socket.SOCK_STREAM)})",
  "except socket.gaierror as e: result = {'gaierrno':e.errno, 'reason':e.strerror}",
  "print(json.dumps(result))",
].join("\n");
async function checkRegistryDNS(networks, isolated, dual) {
  const helperName = network => "dockair-dns-" + network.Id.slice(0, 24);
  const helpers = JSON.parse(await run("container", ["inspect", ...networks.map(helperName)]));
  const ownedIPs = new Map(networks.map(network => {
    const helper = helpers.find(r => r.id === helperName(network));
    assert.equal(helper.configuration.labels["io.dockair.service-dns"], network.Id);
    const address = helper.status.networks.find(n => n.network === network.Name).ipv4Address.split("/")[0];
    assert.ok(isIPv4(address));
    return [network.Name, address];
  }));
  const privateIP = ownedIPs.get(inside);
  const routedIP = ownedIPs.get(outside);
  assert.notEqual(privateIP, routedIP);
  async function query(client, id, subject, expectedHelper) {
    const reply = await guest(id, dns, subject);
    console.log("internal-network-dns-reply", JSON.stringify({ client, subject, expectedHelper, ...reply }));
    assert.equal(reply.helper, expectedHelper);
    assert.ok(Number.isInteger(reply.rcode), "no DNS response from configured helper: " + JSON.stringify(reply));
    return reply;
  }
  const readyName = "dockair-dns-ready.invalid";
  const ready = await query("isolated", isolated.Id, readyName, privateIP);
  assert.ok(ready.rcode === 0 && ready.answers > 0);
  assert.deepEqual(await guest(isolated.Id, resolveIPv4, readyName), ["127.0.0.1"]);
  const registry = "registry-1.docker.io";
  for (const name of [randomUUID() + ".invalid", registry]) {
    const reply = await query("isolated", isolated.Id, name, privateIP);
    assert.deepEqual(reply, { helper: privateIP, rcode: 2, answers: 0 }, "internal DNS must return SERVFAIL for " + name);
  }
  const routed = await query("dual", dual.Id, registry, routedIP);
  assert.ok(routed.rcode === 0 && routed.answers > 0, "routed DNS response: " + JSON.stringify(routed));
  const addresses = await guest(dual.Id, resolveIPv4, registry);
  assert.ok(Array.isArray(addresses) && addresses.length > 0 && addresses.every(isIPv4),
    "libc IPv4 lookup after routed DNS response: " + JSON.stringify(addresses));
  console.log("registry-dns-control-ok", JSON.stringify({ internalHelper: privateIP, unknownRcode: 2, routed, addresses }));
}
async function blocked(id, address, testPort) {
  assert.ok(isIPv4(address));
  const outcome = await guest(id, tcp, address, String(testPort));
  assert.ok(["ETIMEDOUT", "EHOSTUNREACH", "ENETUNREACH", "EACCES", "EPERM"].includes(outcome),
    "Expected isolation from " + address + ":" + testPort + ", observed " + outcome);
  return outcome;
}
async function checkPublishedPorts(isolated, dual) {
  const key = port + "/tcp";
  const configured = isolated.HostConfig.PortBindings[key];
  assert.equal(configured.length, 1);
  assert.equal(configured[0].HostIp, "127.0.0.1");
  assert.ok(Object.hasOwn(isolated.Config.ExposedPorts, key));
  const native = JSON.parse(await run("container", ["inspect", isolated.Name.slice(1), dual.Name.slice(1)]));
  const forwards = info => {
    const guest = native.find(n => n.configuration.labels["io.dockair.id"] === info.Id);
    assert.equal(guest.id, info.Name.slice(1));
    return guest.configuration.publishedPorts;
  };
  const active = dual.NetworkSettings.Ports[key];
  assert.equal(active.length, 1);
  assert.equal(active[0].HostIp, "127.0.0.1");
  const hostPort = Number(active[0].HostPort);
  assert.ok(Number.isInteger(hostPort) && hostPort > 0);
  const dualForward = forwards(dual);
  assert.equal(dualForward.length, 1);
  assert.equal(dualForward[0].hostPort, hostPort);
  assert.equal(dualForward[0].containerPort, port);
  const getDual = async () => {
    const res = await fetch("http://127.0.0.1:" + hostPort + "/marker", { signal: AbortSignal.timeout(4000) });
    assert.equal(res.status, 200);
    assert.equal(await res.text(), marker.dual);
  };
  await getDual();
  const privateBindings = isolated.NetworkSettings.Ports?.[key] ?? [];
  const privateForwards = forwards(isolated);
  const candidates = new Set([
    ...[...configured, ...privateBindings].map(b => Number(b.HostPort)),
    ...privateForwards.map(b => b.hostPort),
  ]);
  for (const candidate of candidates) {
    if (!Number.isInteger(candidate) || candidate === 0) continue;
    const result = await new Promise(resolve => {
      const socket = connect({ host: "127.0.0.1", port: candidate, timeout: 2000 });
      socket.once("error", e => resolve(e.code));
      socket.once("timeout", () => { socket.destroy(); resolve("ETIMEDOUT"); });
      socket.once("connect", () => { socket.destroy(); resolve("connected"); });
    });
    assert.ok(["ECONNREFUSED", "ETIMEDOUT"].includes(result), "internal-only host binding " + candidate + ": " + result);
  }
  assert.deepEqual(privateBindings, []);
  assert.deepEqual(privateForwards, []);
  await getDual();
  return hostPort;
}
function subnet(cidr) {
  const [ip, bits] = cidr.split("/");
  const block = new BlockList();
  block.addSubnet(ip, Number(bits), "ipv4");
  return block;
}
async function owned(type) {
  const args = type === "network" ? ["network", "ls", "-q", "--no-trunc"] : ["ps", "-aq", "--no-trunc"];
  const output = await docker(...args, "--filter", "label=" + projectLabel + "=" + project);
  return output.split(/\s+/u).filter(Boolean);
}
assert.deepEqual(await owned("container"), []);
assert.deepEqual(await owned("network"), []);
try {
  await compose("up", "-d", "--wait");
  const isolated = await inspect("isolated");
  const dual = await inspect("dual");
  const endpoint = await inspect("endpoint");
  assert.deepEqual(Object.keys(isolated.NetworkSettings.Networks), [inside]);
  assert.deepEqual(Object.keys(endpoint.NetworkSettings.Networks), [outside]);
  assert.deepEqual(Object.keys(dual.NetworkSettings.Networks).sort(), [inside, outside]);
  assert.equal(dual.HostConfig.NetworkMode, inside);
  const dualPrivate = dual.NetworkSettings.Networks[inside];
  const dualRouted = dual.NetworkSettings.Networks[outside];
  assert.equal(dualPrivate.GwPriority, 10);
  const gateway = dualRouted.Gateway;
  assert.ok(isIPv4(gateway) && gateway !== dualPrivate.Gateway);
  const route = await docker("exec", dual.Id, "ip", "-4", "route", "show", "default");
  assert.equal(route.split("\n").length, 1);
  assert.deepEqual(route.trim().split(/\s+/u).slice(0, 5), ["default", "via", gateway, "dev", "eth0"]);

  const networks = JSON.parse(await docker("network", "inspect", inside, outside));
  const native = JSON.parse(await run("container", ["network", "inspect", inside, outside]));
  for (const [name, mode] of [[inside, "hostOnly"], [outside, "nat"]]) {
    const engine = networks.find(n => n.Name === name);
    const apple = native.find(n => n.id === name);
    assert.equal(engine.Labels[projectLabel], project);
    assert.equal(engine.Internal, name === inside);
    assert.equal(apple.configuration.labels["io.dockair.id"], engine.Id);
    assert.equal(apple.configuration.mode, mode);
  }
  const isolatedIP = isolated.NetworkSettings.Networks[inside].IPAddress;
  const endpointIP = endpoint.NetworkSettings.Networks[outside].IPAddress;
  const privateRange = subnet(networks.find(n => n.Name === inside).IPAM.Config[0].Subnet);
  const routedRange = subnet(networks.find(n => n.Name === outside).IPAM.Config[0].Subnet);
  assert.ok(privateRange.check(isolatedIP) && !privateRange.check(endpointIP) && routedRange.check(endpointIP));
  assert.deepEqual(await guest(isolated.Id, http, "private-peer", String(port)), [[dualPrivate.IPAddress], marker.dual]);
  assert.deepEqual(await guest(dual.Id, http, "private-client", String(port)), [[isolatedIP], marker.isolated]);
  const expected = [[endpointIP], marker.endpoint];
  assert.deepEqual(await guest(dual.Id, http, endpointIP, String(port)), expected);
  const denied = await blocked(isolated.Id, endpointIP, port);
  assert.deepEqual(await guest(dual.Id, http, endpointIP, String(port)), expected);
  const hostPort = await checkPublishedPorts(isolated, dual);
  console.log("internal-local-control-ok", JSON.stringify({ project, isolatedIP, endpointIP, gateway, route, denied, hostPort }));
  if (probe === "registry") {
    // Resolve once on the Mac. Guest attempts use one numeric address and send no application data or credentials.
    const { address } = await lookup("registry-1.docker.io", { family: 4 });
    assert.ok(!routedRange.check(address) && !privateRange.check(address));
    assert.equal(await guest(dual.Id, tcp, address, "443"), "connected");
    const registryDenied = await blocked(isolated.Id, address, 443);
    assert.equal(await guest(dual.Id, tcp, address, "443"), "connected");
    console.log("registry-tcp-control-ok", JSON.stringify({ address, port: 443, registryDenied }));
    await checkRegistryDNS(networks, isolated, dual);
  }
  console.log("compose-internal-network-ok", project);
} finally {
  try {
    await compose("down", "--volumes");
  } finally {
    // A rejected model or partial up can fail normal down. Only reap resources belonging to this fixture.
    for (const id of await owned("container")) await docker("rm", "-f", "-v", id);
    for (const id of await owned("network")) await docker("network", "rm", id);
    assert.deepEqual(await owned("container"), []);
    assert.deepEqual(await owned("network"), []);
  }
}

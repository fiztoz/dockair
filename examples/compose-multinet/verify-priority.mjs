import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomBytes, randomUUID } from "node:crypto";
import { copyFile, mkdir, writeFile } from "node:fs/promises";
import { isIPv4 } from "node:net";
import { isAbsolute, join } from "node:path";
import { promisify } from "node:util";
import { assertDockairStatus, validateVerifyRoot } from "../compose-watch/verify-lib.mjs";

const fixture = validateVerifyRoot(process.env, "compose-priority");
await assertDockairStatus(fixture);
const [client, binary] = process.argv.slice(2);
assert.ok((client === "docker" && !binary) || (client === "dockair" && isAbsolute(binary)));
const root = join(fixture.root, "checkout");
await mkdir(root);
const base = join(root, "compose.yaml"), overlay = join(root, "priority.json");
await copyFile(new URL("./compose.yaml", import.meta.url), base);
const project = "netpriority-" + randomUUID().slice(0, 12);
const names = {front: project + "_a_front", back: project + "_z_back"};
const label = client === "dockair" ? "com.dockair.compose" : "com.docker.compose";
const args = ["compose", ...(client === "dockair" ? ["--socket", fixture.socket] : []), "-p", project, "-f", base, "-f", overlay];
const execute = promisify(execFile);
const run = async (program, argv) => (await execute(program, argv, {cwd: root, timeout: 90_000, maxBuffer: 1024 * 1024})).stdout.trim();
const docker = (...args) => run("docker", args);
const compose = (...command) => run(binary ?? "docker", [...args, ...command]);
const guest = (id, ...args) => docker("exec", id, ...args);
const suffix = randomBytes(4).toString("hex").match(/../g).join(":");
const mac = {front: "02:11:" + suffix, back: "02:22:" + suffix};
async function inspect(type, name) {
  const [value] = JSON.parse(await docker(type, "inspect", name));
  return value;
}
async function runRound(overrideGateway) {
  const target = overrideGateway ? "back" : "front";
  await writeFile(overlay, JSON.stringify({networks: {front: {name: names.front}, back: {name: names.back}}, services: {
    api: {pull_policy: "never"}, web: {pull_policy: "never"},
    client: {pull_policy: "never", mac_address: mac.front, networks: {
      back: {priority: 5, mac_address: mac.back, ...(overrideGateway ? {gw_priority: 20} : {})},
      front: {priority: 10},
    }},
  }}));
  try {
    await compose("up", "-d", "--wait");
    const consumer = await inspect("container", project + "-client-1");
    assert.equal(consumer.Config.Labels[label + ".project"], project);
    assert.equal(consumer.Config.Labels[label + ".service"], "client");
    assert.equal(consumer.State.Health.Status, "healthy");
    assert.equal(consumer.HostConfig.NetworkMode, names.front, "highest attachment priority must select the primary");
    assert.deepEqual(Object.keys(consumer.NetworkSettings.Networks).sort(), Object.values(names).sort());

    const interfaces = {};
    for (const [side, role, alias] of [["front", "web", "frontend.internal"], ["back", "api", "backend.internal"]]) {
      const network = await inspect("network", names[side]);
      const endpoint = consumer.NetworkSettings.Networks[names[side]];
      assert.equal(network.Labels[label + ".project"], project);
      assert.equal(endpoint.NetworkID, network.Id);
      assert.ok(isIPv4(endpoint.IPAddress) && isIPv4(endpoint.Gateway));
      assert.equal(endpoint.Gateway, network.IPAM.Config[0].Gateway);
      assert.equal(endpoint.MacAddress.toLowerCase(), mac[side], side + " inspect MAC");

      const peer = await inspect("container", project + "-" + role + "-1");
      assert.equal(peer.Config.Labels[label + ".project"], project);
      assert.equal(peer.Config.Labels[label + ".service"], role);
      const peerIP = peer.NetworkSettings.Networks[names[side]].IPAddress;
      assert.ok(isIPv4(peerIP));
      const route = await guest(consumer.Id, "ip", "-4", "route", "get", peerIP);
      const iface = route.match(/\bdev\s+([\w.-]+)/)?.[1];
      assert.ok(iface, "no directly connected interface for " + peerIP + ": " + route);
      assert.equal(route.match(/\bsrc\s+([\d.]+)/)?.[1], endpoint.IPAddress);
      assert.equal(await guest(consumer.Id, "cat", "/sys/class/net/" + iface + "/address"), mac[side]);
      interfaces[side] = {iface, ip: endpoint.IPAddress, gateway: endpoint.Gateway, mac: mac[side]};

      const nonce = randomUUID();
      await guest(peer.Id, "sh", "-ec", 'printf "%s\\n" "$1" > /www/priority', "--", nonce);
      assert.equal(await guest(consumer.Id, "wget", "-qO-", "http://" + alias + ":8080/priority"), nonce);
    }
    assert.notEqual(interfaces.front.iface, interfaces.back.iface);
    assert.notEqual(interfaces.front.gateway, interfaces.back.gateway);
    const defaults = (await guest(consumer.Id, "ip", "-4", "route", "show", "default")).split("\n");
    assert.equal(defaults.length, 1);
    const selected = defaults[0].match(/^default via ([\d.]+) dev ([\w.-]+)(?:\s|$)/);
    assert.ok(selected, "unrecognized guest default route: " + defaults[0]);
    assert.equal(selected[1], interfaces[target].gateway);
    assert.equal(selected[2], interfaces[target].iface);
    console.log(JSON.stringify({client, project, explicitGateway: overrideGateway, primary: consumer.HostConfig.NetworkMode,
      defaultRoute: defaults[0], interfaces, dnsHTTP: ["frontend.internal", "backend.internal"]}));
  } finally {
    await compose("down", "--volumes");
    assert.equal(await docker("ps", "-aq"), "");
    assert.equal(await docker("network", "ls", "-q", "--filter", "label=" + label + ".project=" + project), "");
  }
}
assert.equal(await docker("ps", "-aq"), "");
await runRound(false);
await runRound(true);
console.log("compose-network-priority-ok client=" + client + " rounds=2");

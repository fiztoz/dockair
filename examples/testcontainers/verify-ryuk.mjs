import assert from "node:assert/strict";
import Docker from "dockerode";
import { GenericContainer, Wait, getContainerRuntimeClient } from "testcontainers";

const [name, mode] = process.argv.slice(2);
assert.deepEqual(Object.keys(process.env).filter(key => /^(TESTCONTAINERS_|RYUK_)/.test(key)), []);
const socketPath = new URL(process.env.DOCKER_HOST).pathname;
const { info: { containerRuntime } } = await getContainerRuntimeClient();
assert.equal(containerRuntime.remoteSocketPath, socketPath);
assert.equal(containerRuntime.operatingSystem, "DockAir on macOS");
const docker = new Docker({ socketPath });
const container = await new GenericContainer("python:3.12-alpine")
  .withName(name)
  .withResourcesQuota({ memory: 0.25, cpu: 1 })
  .withExposedPorts(8080)
  .withCommand(["sh", "-ec", "mkdir -p /www && echo cleanup-ready > /www/index.html && exec python3 -m http.server 8080 --directory /www"])
  .withWaitStrategy(Wait.forHttp("/", 8080))
  .withStartupTimeout(30_000)
  .start();
const host = container.getHost();
const port = container.getMappedPort(8080);
const response = await fetch(`http://${host}:${port}/`, {
  signal: AbortSignal.timeout(5000),
});
assert.equal(response.status, 200);
assert.equal(await response.text(), "cleanup-ready\n");
const info = await docker.getContainer(container.getId()).inspect();
const session = info.Config.Labels["org.testcontainers.session-id"];
assert.ok(session);
const labels = { "org.testcontainers.session-id": session };
const volume = await docker.createVolume({ Name: name + "-volume", Labels: labels });
const network = await docker.createNetwork({ Name: name + "-network", Labels: labels });
const mounted = await docker.createContainer({
  name: name + "-mounted", Image: "alpine:3.22", Cmd: ["sleep", "300"], Labels: labels,
  HostConfig: { Memory: 268435456, NanoCpus: 1000000000, NetworkMode: "none",
    Mounts: [{ Type: "volume", Source: volume.Name, Target: "/data" }] },
});
await mounted.start();
const reapers = (await docker.listContainers()).filter(item => item.Labels["org.testcontainers.ryuk"] === "true");
assert.equal(reapers.length, 1);
const reaper = await docker.getContainer(reapers[0].Id).inspect();
assert.match(reaper.Config.Image, /(?:^|\/)testcontainers\/ryuk:0\.14\.0$/);
assert.equal(Boolean(reaper.HostConfig.Privileged), false);
console.log(JSON.stringify({ ready: true, session, host, port, workload: container.getId(), mounted: mounted.id,
  volume: volume.Name, network: network.id, reaper: reapers[0].Id }));
// No explicit resource cleanup: exercise the reaper connection closing on exit.
await new Promise(resolve => setTimeout(resolve, 200));
if (mode === "killed") process.kill(process.pid, "SIGKILL");

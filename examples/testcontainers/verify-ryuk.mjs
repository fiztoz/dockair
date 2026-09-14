import assert from "node:assert/strict";
import Docker from "dockerode";
import { GenericContainer, Wait } from "testcontainers";

const [name, mode] = process.argv.slice(2);
const docker = new Docker({ socketPath: new URL(process.env.DOCKER_HOST).pathname });
assert.equal((await docker.info()).OperatingSystem, "DockAir on macOS");
const container = await new GenericContainer("alpine:3.22")
  .withName(name)
  .withResourcesQuota({ memory: 0.25, cpu: 1 })
  .withCommand(["sh", "-c", "echo cleanup-ready; sleep 300"])
  .withWaitStrategy(Wait.forLogMessage("cleanup-ready"))
  .withStartupTimeout(30_000)
  .start();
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
console.log(JSON.stringify({ ready: true, session, workload: container.getId(), mounted: mounted.id,
  volume: volume.Name, network: network.id, reaper: reapers[0].Id }));
// No explicit resource cleanup: exercise the reaper connection closing on exit.
await new Promise(resolve => setTimeout(resolve, 200));
if (mode === "killed") process.kill(process.pid, "SIGKILL");

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { GenericContainer, getContainerRuntimeClient } from "testcontainers";

const marker = process.env.DOCKAIR_PROBE_MARKER;
const expected = process.env.DOCKAIR_PROBE_EXPECT_SOCKET;
assert.ok(marker && process.env.DOCKAIR_PROBE_RECEIPT && expected, "run verify-default-socket.py");
const runtime = await getContainerRuntimeClient();
assert.equal(runtime.info.containerRuntime.operatingSystem, "DockAir on macOS");
// getById constructs a local Dockerode handle using the selected client's modem.
const transport = await runtime.container.getById(marker).modem.getSocketPath();
assert.equal(transport, expected);
console.log(`DOCKAIR_SOCKET ${transport}`);
const guest = await new GenericContainer("alpine:3.22")
  .withLabels({ "test.dockair.default-socket": marker })
  .withEnvironment({ PROOF: marker })
  .withCommand(["sleep", "180"])
  .start();
const result = await guest.exec(["sh", "-c", 'printf %s "$PROOF"']);
assert.equal(result.exitCode, 0);
assert.equal(result.stdout, marker);
assert.equal(readFileSync(process.env.DOCKAIR_PROBE_RECEIPT, "ascii"), guest.getId());
console.log(`DOCKAIR_PROOF ${marker} ${guest.getId()}`);
// The default reaper removes the workload when this process exits.

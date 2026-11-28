import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { isIPv4 } from "node:net";
import { GenericContainer, Network, Wait, getContainerRuntimeClient } from "testcontainers";

const runtime = await getContainerRuntimeClient();
assert.ok(process.env.DOCKER_HOST?.startsWith("unix://"), "select DockAir's Unix socket");
assert.equal(runtime.info.containerRuntime.remoteSocketPath, new URL(process.env.DOCKER_HOST).pathname);
assert.equal(runtime.info.containerRuntime.operatingSystem, "DockAir on macOS");

const run = randomUUID();
const serviceName = "dockair-http-" + run;
const aliases = process.argv[2] !== "--name";
const serviceAlias = "private-api";
const network = await new Network().start();
const started = [];
const errors = [];
const created = new Set();
class AliasContainer extends GenericContainer {
  // Testcontainers calls this lifecycle hook with the Docker create ID before starting the workload.
  async containerCreated(id) {
    const record = await runtime.container.inspect(runtime.container.getById(id));
    assert.equal(record.Id, id);
    assert.equal(record.State.Status, "created");
    created.add(id);
  }
}
try {
  function workload(name, alias) {
    const Constructor = aliases ? AliasContainer : GenericContainer;
    const spec = new Constructor("python:3.12-alpine")
      .withPlatform("linux/arm64")
      .withResourcesQuota({ memory: 0.25, cpu: 1 })
      .withName(name)
      .withNetwork(network);
    return aliases ? spec.withNetworkAliases(alias) : spec;
  }
  const service = await workload(serviceName, serviceAlias)
    .withCopyContentToContainer([{ content: run, target: "/tmp/prestart-proof.txt" }])
    .withEnvironment({ RECEIPT: run })
    .withCommand(["python3", "-u", "-c", `
import http.server, os
assert open("/tmp/prestart-proof.txt").read() == os.environ["RECEIPT"]
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/proof":
            return self.send_error(404)
        self.send_response(200)
        self.end_headers()
        self.wfile.write((os.environ["RECEIPT"] + " " + self.client_address[0]).encode())
server = http.server.HTTPServer(("0.0.0.0", 8080), Handler)
print("service ready")
server.serve_forever()
`])
    .withWaitStrategy(Wait.forLogMessage("service ready"))
    .start();
  started.push(service);
  const peer = await workload("dockair-peer-" + run, "private-peer")
    .withCommand(["sleep", "300"]).start();
  started.push(peer);

  const endpoints = [service, peer].map(container => {
    const settings = container.getNetworkSettings();
    assert.deepEqual(Object.keys(settings).sort(), (aliases ? ["bridge", network.getName()] : [network.getName()]).sort());
    if (aliases) assert.ok(isIPv4(settings.bridge.ipAddress));
    const endpoint = settings[network.getName()];
    assert.equal(endpoint.networkId, network.getId());
    assert.ok(isIPv4(endpoint.ipAddress));
    return endpoint.ipAddress;
  });
  assert.notEqual(endpoints[0], endpoints[1]);
  const result = await peer.exec(["python3", "-c", `
import http.client, json, socket, sys
name = sys.argv[1]
resolved = socket.gethostbyname(name)
connection = http.client.HTTPConnection(name, 8080, timeout=10)
connection.request("GET", "/proof")
response = connection.getresponse()
print(json.dumps([resolved, response.status, response.read().decode()]))
connection.close()
`, aliases ? serviceAlias : serviceName]);
  assert.equal(result.exitCode, 0, result.stderr);
  assert.deepEqual(JSON.parse(result.stdout), [endpoints[0], 200, run + " " + endpoints[1]]);
  if (aliases) {
    const reverse = await service.exec(["python3", "-c", "import socket; print(socket.gethostbyname('private-peer'))"]);
    assert.equal(reverse.exitCode, 0, reverse.stderr);
    assert.equal(reverse.stdout.trim(), endpoints[1]);
    for (const container of started) {
      const inspected = await runtime.container.inspect(runtime.container.getById(container.getId()));
      assert.equal(inspected.Id, container.getId());
      assert.ok(created.has(inspected.Id));
    }
    console.log("testcontainers-aliases-ok: private-api returned HTTP 200; private-peer resolved; both containers retained bridge and custom addresses");
  }
} catch (error) {
  errors.push(error);
} finally {
  const cleanup = await Promise.allSettled(started.map(container =>
    container.stop({ timeout: 1_000, remove: true, removeVolumes: true })));
  for (const result of cleanup) if (result.status === "rejected") errors.push(result.reason);
  try { await network.stop(); } catch (error) { errors.push(error); }
}
if (errors.length) throw new AggregateError(errors, "custom-network verification failed");
console.log("testcontainers-network-ok: service name resolved, HTTP 200 received on the private network");

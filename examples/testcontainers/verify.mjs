import assert from "node:assert/strict";
import dgram from "node:dgram";
import { GenericContainer, Wait, getContainerRuntimeClient } from "testcontainers";

const port = Number(process.argv[2]);
const name = process.argv[3];
assert.ok(Number.isInteger(port) && port > 0 && port <= 65535, "provide an explicit free host port");
assert.ok(name?.startsWith("dockair-testcontainers-"), "provide a unique test container name");
assert.equal(process.env.TESTCONTAINERS_RYUK_DISABLED, "true");
assert.ok(process.env.DOCKER_HOST?.startsWith("unix://"), "select DockAir's Unix socket");
// Testcontainers can try other runtimes if configuration fails. Check its
// selected endpoint before permitting any image or container mutations.
const client = await getContainerRuntimeClient();
assert.equal(client.info.containerRuntime.remoteSocketPath, new URL(process.env.DOCKER_HOST).pathname);
assert.equal(client.info.containerRuntime.operatingSystem, "DockAir on macOS");

function workload(suffix, exposed) {
  return new GenericContainer("python:3.12-alpine")
    .withName(name + suffix)
    .withPlatform("linux/arm64")
    .withEnvironment({ PROOF: "testcontainers-environment" })
    .withLabels({ "dockair-test": "testcontainers" })
    .withResourcesQuota({ memory: 0.25, cpu: 1 })
    .withCopyContentToContainer([{ content: "testcontainers-prestart-ok", target: "/tmp/prestart-proof.txt" }])
    .withCommand(["python3", "-u", "-c", `
import http.server, socket, threading
assert open("/tmp/prestart-proof.txt").read() == "testcontainers-prestart-ok"
udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
udp.bind(("0.0.0.0", 8081))
def echo():
    while True:
        data, address = udp.recvfrom(4096)
        udp.sendto(data, address)
threading.Thread(target=echo, daemon=True).start()
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"testcontainers-http-ok")
http.server.HTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
`])
    .withExposedPorts(...exposed)
    .withWaitStrategy(Wait.forHttp("/", 8080).forResponsePredicate(body => body === "testcontainers-http-ok"))
    .withStartupTimeout(30_000);
}

async function verify(container, suffix) {
  assert.equal(container.getHost(), "127.0.0.1");
  assert.equal(container.getName(), `/${name}${suffix}`);
  const response = await fetch(`http://${container.getHost()}:${container.getMappedPort(8080)}/`);
  assert.equal(await response.text(), "testcontainers-http-ok");

  const executed = await container.exec([
    "sh", "-c", "printf '%s' \"$PROOF\"; printf testcontainers-stderr >&2; exit 7",
  ]);
  assert.equal(executed.exitCode, 7);
  assert.equal(executed.stdout, "testcontainers-environment");
  assert.equal(executed.stderr, "testcontainers-stderr");

  await container.copyContentToContainer([{ content: "testcontainers-copy-ok", target: "/tmp/copy-proof.txt" }]);
  const copied = await container.exec(["cat", "/tmp/copy-proof.txt"]);
  assert.equal(copied.exitCode, 0);
  assert.equal(copied.stdout, "testcontainers-copy-ok");
}

async function verifyUDP(container) {
  const socket = dgram.createSocket("udp4");
  try {
    await new Promise((resolve, reject) => {
      const timeout = setTimeout(() => reject(new Error("UDP echo timed out")), 5000);
      socket.once("error", error => { clearTimeout(timeout); reject(error); });
      socket.once("message", data => {
        clearTimeout(timeout);
        try { assert.equal(data.toString(), "testcontainers-udp-ok"); resolve(); } catch (error) { reject(error); }
      });
      socket.send("testcontainers-udp-ok", container.getMappedPort("8081/udp"), container.getHost());
    });
  } finally {
    socket.close();
  }
}

const started = [];
try {
  const explicit = await workload("-explicit", [{ container: 8080, host: port }]).start();
  started.push(explicit);
  assert.equal(explicit.getMappedPort(8080), port);
  await verify(explicit, "-explicit");

  // Await every start before cleanup, including when one sibling fails.
  const results = await Promise.allSettled(["-dynamic-a", "-dynamic-b"].map(async suffix => {
    const container = await workload(suffix, [8080, "8081/udp"]).start();
    started.push(container);
    return container;
  }));
  for (const result of results) if (result.status === "rejected") throw result.reason;
  const dynamic = results.map(result => result.value);
  assert.equal(new Set(started.map(container => container.getMappedPort(8080))).size, 3);
  assert.equal(new Set(dynamic.map(container => container.getMappedPort("8081/udp"))).size, 2);
  for (const [index, container] of dynamic.entries()) {
    for (const target of [8080, "8081/udp"]) {
      assert.ok(container.getMappedPort(target) >= 32768 && container.getMappedPort(target) <= 49151);
    }
    await verify(container, index === 0 ? "-dynamic-a" : "-dynamic-b");
    await verifyUDP(container);
  }
} finally {
  const stopped = await Promise.allSettled(started.map(container =>
    container.stop({ timeout: 1_000, remove: true, removeVolumes: true })));
  for (const result of stopped) if (result.status === "rejected") throw result.reason;
}

console.log("testcontainers-native-ok: pre-start injection, explicit TCP, concurrent dynamic TCP/UDP");

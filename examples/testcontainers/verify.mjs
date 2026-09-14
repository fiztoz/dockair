import assert from "node:assert/strict";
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

let container;
try {
  container = await new GenericContainer("python:3.12-alpine")
    .withName(name)
    .withPlatform("linux/arm64")
    .withEnvironment({ PROOF: "testcontainers-environment" })
    .withLabels({ "dockair-test": "testcontainers" })
    .withResourcesQuota({ memory: 0.25, cpu: 1 })
    .withCommand([
      "sh", "-c",
      "mkdir -p /tmp/www; printf testcontainers-http-ok > /tmp/www/index.html; exec python3 -m http.server 8080 --directory /tmp/www",
    ])
    .withExposedPorts({ container: 8080, host: port })
    .withWaitStrategy(Wait.forHttp("/", 8080).forResponsePredicate(body => body === "testcontainers-http-ok"))
    .withStartupTimeout(30_000)
    .start();

  assert.equal(container.getHost(), "127.0.0.1");
  assert.equal(container.getMappedPort(8080), port);
  assert.equal(container.getName(), `/${name}`);
  const response = await fetch(`http://${container.getHost()}:${container.getMappedPort(8080)}/`);
  assert.equal(await response.text(), "testcontainers-http-ok");

  const executed = await container.exec([
    "sh", "-c", "printf '%s' \"$PROOF\"; printf testcontainers-stderr >&2; exit 7",
  ]);
  assert.equal(executed.exitCode, 7);
  assert.equal(executed.stdout, "testcontainers-environment");
  assert.equal(executed.stderr, "testcontainers-stderr");

  // This copy is deliberately after start: pre-start archive injection is a
  // separate compatibility milestone in the pinned native runtime.
  await container.copyContentToContainer([{ content: "testcontainers-copy-ok", target: "/tmp/copy-proof.txt" }]);
  const copied = await container.exec(["cat", "/tmp/copy-proof.txt"]);
  assert.equal(copied.exitCode, 0);
  assert.equal(copied.stdout, "testcontainers-copy-ok");
} finally {
  if (container) await container.stop({ timeout: 1_000, remove: true, removeVolumes: true });
}

console.log("testcontainers-native-ok");

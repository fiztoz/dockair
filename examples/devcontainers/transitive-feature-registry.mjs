import assert from "node:assert/strict";
import { execFile, spawn } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { once } from "node:events";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import https from "node:https";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const execute = promisify(execFile);
const registrySource = fileURLToPath(new URL("../../scripts/tests/fixtures/registry-credentials/", import.meta.url));
const digest = bytes => "sha256:" + createHash("sha256").update(bytes).digest("hex");

// Publish from outside the workspace so the build can obtain the three installers
// only as OCI artifacts. The registry and its ephemeral trust root are local to this run.
export async function transitiveFeatureRegistry({ root, host, env, cli, token }) {
  const dir = join(root, "feature-registry");
  await mkdir(dir, { mode: 0o700 });
  const ca = join(dir, "ca.pem"), key = join(dir, "key.pem"), binary = join(dir, "registry");
  const cnf = join(dir, "tls.cnf");
  await writeFile(cnf, [
    "[req]", "prompt=no", "distinguished_name=dn", "x509_extensions=ext", "[dn]", "CN=localhost", "[ext]",
    "subjectAltName=IP:127.0.0.1", "basicConstraints=critical,CA:TRUE",
    "keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign", "extendedKeyUsage=serverAuth",
  ].join("\n") + "\n");
  await execute("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-config", cnf,
    "-keyout", key, "-out", ca], { env: host });
  await execute("go", ["build", "-trimpath", "-o", binary, "."], { cwd: registrySource,
    env: { ...host, GOWORK: "off", GOPROXY: "off", GOTOOLCHAIN: "local" }, timeout: 90_000 });

  const password = randomUUID(), requests = join(dir, "reads");
  // The native harness can kill Node at its outer deadline. EOF on Node's
  // private pipe stops the registry even when JavaScript cannot run finally.
  const lifetime = [
    'exec 3<&0', '"$@" </dev/null 3<&- &', 'registry=$!',
    '(IFS= read -r line || :; kill "$registry" 2>/dev/null) <&3 &', 'watcher=$!',
    'exec 3<&-', 'wait "$registry" 2>/dev/null; status=$?', 'kill "$watcher" 2>/dev/null || :',
    'wait "$watcher" 2>/dev/null || :', 'exit "$status"',
  ].join("\n");
  const server = spawn("/bin/sh", ["-c", lifetime, "dockair-feature-registry", binary, ca, key, "basic"], {
    env: { ...host, DOCKAIR_FIXTURE_PASSWORD: password, DOCKAIR_FIXTURE_REQUESTS: join(dir, "requests"),
      DOCKAIR_FIXTURE_READ_LOG: requests }, stdio: ["pipe", "pipe", "inherit"],
  });
  const exited = once(server, "exit");
  const lines = createInterface({ input: server.stdout });
  async function close() {
    lines.close();
    server.stdin.end();
    await exited;
  }
  try {
    const address = await Promise.race([once(lines, "line").then(([line]) => line),
      exited.then(([code]) => { throw Error("Feature registry exited (" + code + ")"); })]);
    assert.match(address, /^127\.0\.0\.1:\d+$/);
    const auth = Buffer.from("fixture:" + password).toString("base64");
    await writeFile(join(env.DOCKER_CONFIG, "config.json"), JSON.stringify({ auths: { [address]: { auth } } }), { mode: 0o600 });
    const clientEnv = { ...env, NODE_EXTRA_CA_CERTS: ca, NO_PROXY: "127.0.0.1" };
    const namespace = "dockair/features";
    const artifacts = {};
    const readResource = async (id, path) => {
      const request = https.get("https://" + address + "/v2/" + namespace + "/" + id + "/" + path, {
        ca: await readFile(ca), headers: { Authorization: "Basic " + auth }, timeout: 5000,
      });
      request.on("timeout", () => request.destroy(Error("Timed out reading OCI artifact")));
      const [response] = await once(request, "response");
      assert.equal(response.statusCode, 200);
      const chunks = [];
      for await (const chunk of response) chunks.push(chunk);
      return Buffer.concat(chunks);
    };
    const output = "/usr/local/share/dockair-order";
    for (const [id, previous] of [["producer"], ["intermediate", "producer"], ["consumer", "intermediate"]]) {
      const metadata = { id, name: id, version: "1.0.0" };
      if (previous) {
        metadata.dependsOn = { [artifacts[previous].resolved]: previous === "producer" ? { value: token } : {} };
      } else {
        metadata.options = { value: { type: "string", default: "unset" } };
      }
      const source = join(dir, id);
      await mkdir(source);
      await writeFile(join(source, "devcontainer-feature.json"), JSON.stringify(metadata));
      const install = previous ? [
        'test -s "$dir/' + previous + '"',
        'printf "%s/' + id + '\\n" "$(cat "$dir/' + previous + '")" > "$dir/' + id + '"',
      ] : ['mkdir -p "$dir"', 'printf "%s\\n" "$VALUE" > "$dir/producer"'];
      await writeFile(join(source, "install.sh"), ["#!/bin/sh", "set -eu", "dir=" + output,
        ...install, 'printf "' + id + '\\n" >> "$dir/sequence"'].join("\n") + "\n", { mode: 0o755 });
      const publish = await execute(process.execPath, [cli, "features", "publish", source,
        "--registry", address, "--namespace", namespace], { env: clientEnv, cwd: dir, timeout: 30_000 });
      const manifestDigest = JSON.parse(publish.stdout)[id].digest;
      const manifestBytes = await readResource(id, "manifests/" + manifestDigest);
      assert.equal(digest(manifestBytes), manifestDigest);
      const manifest = JSON.parse(manifestBytes);
      assert.equal(manifest.config.mediaType, "application/vnd.devcontainers");
      assert.deepEqual(JSON.parse(manifest.annotations["dev.containers.metadata"]).dependsOn, metadata.dependsOn);
      assert.equal(manifest.layers.length, 1);
      const [layer] = manifest.layers;
      assert.equal(layer.mediaType, "application/vnd.devcontainers.layer.v1+tar");
      assert.equal(digest(await readResource(id, "blobs/" + layer.digest)), layer.digest);
      const resource = address + "/" + namespace + "/" + id;
      artifacts[id] = { resolved: resource + "@" + manifestDigest, tag: resource + ":1", digest: manifestDigest, layer: layer.digest };
    }
    // Discard the publisher's own manifest and layer requests from the consumption evidence.
    const readOffset = (await readFile(requests)).length;
    return {
      close, artifacts, clientEnv,
      async verify(workspaceConfig) {
        const lock = JSON.parse(await readFile(join(workspaceConfig, "devcontainer-lock.json"), "utf8")).features;
        const { producer, intermediate, consumer } = artifacts;
        assert.deepEqual(Object.keys(lock).sort(), [producer.resolved, intermediate.resolved, consumer.tag].sort());
        const reads = (await readFile(requests)).subarray(readOffset).toString().trim().split("\n");
        for (const [id, key, dependencies] of [["producer", producer.resolved, []], ["intermediate", intermediate.resolved,
          [producer.resolved]], ["consumer", consumer.tag, [intermediate.resolved]]]) {
          const artifact = artifacts[id];
          assert.equal(lock[key].resolved, artifact.resolved);
          assert.equal(lock[key].integrity, artifact.digest);
          assert.deepEqual(lock[key].dependsOn ?? [], dependencies);
          assert.ok(reads.includes("GET true /v2/" + namespace + "/" + id + "/blobs/" + artifact.layer), id + " layer not fetched");
        }
        console.log("Locked OCI Feature manifests " + JSON.stringify(Object.fromEntries(
          Object.entries(artifacts).map(([name, artifact]) => [name, artifact.digest]))));
      },
    };
  } catch (error) {
    await close();
    throw error;
  }
}

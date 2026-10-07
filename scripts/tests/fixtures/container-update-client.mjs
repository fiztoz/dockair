// Real Docker CLI + HTTP against the fixture gateway; never a native VM.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { request } from "node:http";
import { promisify } from "node:util";

const [socket, container, docker] = process.argv.slice(2);
assert.ok(socket && container && docker, "expected socket, container and Docker executable");
const execute = promisify(execFile);
const cli = (...args) => execute(docker, ["--host", "unix://" + socket, ...args], {
  timeout: 5000, maxBuffer: 1024 * 1024,
});
const inspect = async () => JSON.parse((await cli("inspect", container)).stdout)[0];
function post(value) {
  return new Promise((resolve, reject) => {
    const body = JSON.stringify(value);
    const req = request({
      socketPath: socket, method: "POST", path: `/v1.45/containers/${container}/update`,
      headers: { "Content-Type": "application/json", "Content-Length": Buffer.byteLength(body) },
    }, response => {
      const chunks = [];
      response.on("data", chunk => chunks.push(Buffer.from(chunk)));
      response.on("error", reject);
      response.on("end", () => resolve({
        status: response.statusCode, body: JSON.parse(Buffer.concat(chunks).toString("utf8")),
      }));
    });
    req.setTimeout(5000, () => req.destroy(new Error("fixture request timed out")));
    req.on("error", reject);
    req.end(body);
  });
}

const before = await inspect();
assert.equal(before.State.Running, true);
for (const [argument, name, retries] of [
  ["on-failure:3", "on-failure", 3], ["always", "always", 0],
  ["unless-stopped", "unless-stopped", 0], ["no", "no", 0],
]) {
  const updated = await cli("update", "--restart=" + argument, container);
  assert.equal(updated.stdout.trim(), container);
  assert.equal(updated.stderr, "");
  const current = await inspect();
  assert.deepEqual(current.HostConfig.RestartPolicy, { Name: name, MaximumRetryCount: retries });
  assert.equal(current.Id, before.Id);
  assert.equal(current.State.StartedAt, before.State.StartedAt);
  assert.equal(current.State.Running, true);
  assert.equal(current.HostConfig.Memory, before.HostConfig.Memory);
  assert.equal(current.RestartCount, before.RestartCount);
}

const unchanged = await inspect();
// Docker CLI serializes --pids-limit=0 as null (no update), but -1 is explicit.
for (const [option, field] of [["--memory=512m", "Memory"], ["--pids-limit=-1", "PidsLimit"]]) {
  await assert.rejects(cli("update", "--restart=always", option, container), error => {
    assert.equal(error.code, 1);
    assert.match(error.stderr, new RegExp("does not support.*" + field));
    return true;
  }, "must reject unsupported update " + option);
  const current = await inspect();
  assert.deepEqual(current.HostConfig, unchanged.HostConfig);
  assert.equal(current.HostConfig.RestartPolicy.Name, "no", "unsupported mixed update must not partially apply");
  assert.equal(current.HostConfig.Memory, before.HostConfig.Memory);
}

for (const [field, value] of [["PidsLimit", 0], ["MemorySwappiness", 0], ["OomKillDisable", false]]) {
  const rejected = await post({ RestartPolicy: { Name: "always" }, [field]: value });
  assert.equal(rejected.status, 501, "must reject an explicit pointer value for " + field);
  assert.deepEqual((await inspect()).HostConfig, unchanged.HostConfig);
}

const noop = await post({ RestartPolicy: { Name: "", MaximumRetryCount: 0 }, CpuShares: 0 });
assert.equal(noop.status, 200);
assert.deepEqual(noop.body, { Warnings: [] });
assert.equal((await inspect()).HostConfig.RestartPolicy.Name, "no");
const invalid = await post({ RestartPolicy: { Name: "invalid-policy" } });
assert.equal(invalid.status, 400);
assert.equal((await inspect()).HostConfig.RestartPolicy.Name, "no");
console.log("container-update-client-ok");

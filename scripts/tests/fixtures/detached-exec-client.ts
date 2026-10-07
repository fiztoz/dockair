// Real Docker CLI + HTTP transport against a fixture-backed gateway. No VM.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { request } from "node:http";
import type { IncomingHttpHeaders } from "node:http";
import { promisify } from "node:util";

const [socket, container, docker] = process.argv.slice(2);
assert.ok(socket && container && docker, "expected socket, fixture container and Docker executable");
const execute = promisify(execFile);

interface Reply {
  status: number;
  headers: IncomingHttpHeaders;
  body: string;
}
function call(method: string, path: string, value?: Record<string, unknown>): Promise<Reply> {
  return new Promise((resolve, reject) => {
    const body = value === undefined ? "" : JSON.stringify(value);
    const req = request({
      socketPath: socket, method, path,
      headers: { "Content-Type": "application/json", "Content-Length": Buffer.byteLength(body) },
    }, response => {
      const chunks: Buffer[] = [];
      response.on("data", chunk => chunks.push(Buffer.from(chunk)));
      response.on("error", reject);
      response.on("end", () => resolve({
        status: response.statusCode ?? 0, headers: response.headers,
        body: Buffer.concat(chunks).toString("utf8"),
      }));
    });
    req.setTimeout(5000, () => req.destroy(new Error("fixture request timed out")));
    req.on("error", reject);
    req.end(body);
  });
}

const created = await call("POST", `/containers/${container}/exec`, {
  Cmd: ["fixture-detached-http"], AttachStdout: true, AttachStderr: true,
});
assert.equal(created.status, 201, created.body);
const id: string = JSON.parse(created.body).Id;
assert.ok(id);
const started = await call("POST", `/exec/${id}/start`, { Detach: true, Tty: false });
assert.equal(started.status, 200, started.body);
assert.equal(started.body, "", "detached response must not contain guest output");
assert.equal(started.headers.upgrade, undefined);
assert.notEqual(started.headers["content-type"], "application/vnd.docker.raw-stream");
assert.equal(JSON.parse((await call("GET", `/exec/${id}/json`)).body).Running, true,
  "HTTP acknowledgment must precede command completion");
assert.equal((await call("POST", `/exec/${id}/start`, { Detach: true, Tty: false })).status, 409);

const until = performance.now() + 5000;
let completed = false;
while (performance.now() < until) {
  const details = JSON.parse((await call("GET", `/exec/${id}/json`)).body);
  if (!details.Running) {
    assert.equal(details.ExitCode, 23);
    completed = true;
    break;
  }
  await Bun.sleep(20);
}
assert.ok(completed, "fixture exec must complete without an attached output consumer");
const result = await execute(docker, ["--host", "unix://" + socket, "exec", "--detach", container, "fixture-detached-cli"], {
  timeout: 5000, maxBuffer: 1024 * 1024,
});
assert.equal(result.stdout, "");
assert.equal(result.stderr, "");
console.log("detached-exec-client-ok");

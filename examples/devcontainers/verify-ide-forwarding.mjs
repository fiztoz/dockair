import assert from "node:assert/strict";
import { connect, createServer } from "node:net";
import { randomUUID } from "node:crypto";
import { setTimeout as delay } from "node:timers/promises";

export async function availableLoopbackPort() {
  const listener = createServer();
  await new Promise((resolve, reject) => listener.once("error", reject).listen(0, "127.0.0.1", resolve));
  const port = listener.address().port;
  await new Promise((resolve, reject) => listener.close(error => error ? reject(error) : resolve()));
  return port;
}

export async function requireRefused(port) {
  const attempt = new Promise((resolve, reject) => {
    const socket = connect({ host: "127.0.0.1", port });
    socket.setTimeout(2000, () => socket.destroy(new Error("Connection probe timed out")));
    socket.once("error", reject);
    socket.once("connect", () => { socket.destroy(); resolve(); });
  });
  await assert.rejects(attempt, { code: "ECONNREFUSED" }, "expected the Mac loopback port to refuse connections");
}

export async function checkForwardedHTTP(session, docker) {
  const port = session.editorForwardPort;
  assert.ok(Number.isInteger(port) && port > 1023 && port <= 65535);
  const id = session.containerID;
  const [details] = JSON.parse(await docker(["inspect", id]));
  assert.equal(details.Config.Labels["devcontainer.local_folder"], session.workspace);
  assert.deepEqual(details.HostConfig.PortBindings ?? {}, {}, "the app must have no Docker host port bindings");
  assert.ok(Object.values(details.NetworkSettings.Ports ?? {}).every(bindings => !bindings?.length));
  const token = randomUUID();
  await docker(["exec", id, "python3", "-c",
    "from pathlib import Path; import sys; Path('/tmp/dockair-editor-forward/index.html').write_text(sys.argv[1])", token]);
  const endpoint = "http://127.0.0.1:" + port + "/";
  const guestRead = ["exec", id, "python3", "-c",
    "import sys, urllib.request; print(urllib.request.urlopen(sys.argv[1], timeout=3).read().decode())", endpoint];
  const guestDeadline = Date.now() + 5000;
  while (true) {
    try {
      assert.equal((await docker(guestRead)).trim(), token);
      break;
    } catch (error) {
      if (error instanceof assert.AssertionError || Date.now() >= guestDeadline) throw error;
      await delay(100);
    }
  }
  const until = Date.now() + 30_000;
  let listener;
  while (true) {
    try {
      const response = await fetch(endpoint, { redirect: "error", signal: AbortSignal.timeout(2000) });
      assert.equal(response.status, 200);
      assert.equal(await response.text(), token);
      listener = response.headers.get("X-DockAir-Listener");
      assert.match(listener ?? "", /^[a-f0-9-]{36}$/i, "expected the workload's listener identity");
      break;
    } catch (error) {
      if (error instanceof assert.AssertionError || Date.now() >= until) throw error;
      await delay(200);
    }
  }
  const boot = (await docker(["exec", id, "cat", "/proc/sys/kernel/random/boot_id"])).trim();
  assert.match(boot, /^[a-f0-9-]{36}$/i);
  return { id: details.Id, startedAt: details.State.StartedAt, boot, listener, token, port };
}

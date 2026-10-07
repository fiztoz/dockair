// A manual VS Code check uses an isolated profile and private DockAir gateway.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { cp, mkdir, mkdtemp, readFile, readdir, symlink, writeFile, chmod } from "node:fs/promises";
import { createHash, randomBytes } from "node:crypto";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { promisify } from "node:util";
import { fileURLToPath } from "node:url";

const execute = promisify(execFile);
const example = dirname(fileURLToPath(import.meta.url));
const dockair = join(example, "../../bin/dockair");
const cli = join(example, "node_modules/@devcontainers/cli/devcontainer.js");
const code = "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code";
const mode = process.argv[2];
const stages = ["initial", "repeat", "reload", "reconnect", "settled"];
const terminalProof = "feature-option-ok|aarch64|ide-terminal-ok\n";
assert.ok(["prepare", "checkpoint", "restart-gateway", "check", "editor-failed", "soak-next", "soak-save", "soak-restart", "soak-check", "forward-check", "cleanup"].includes(mode),
  "usage: verify-ide.mjs prepare | checkpoint SESSION --editor-ready | restart-gateway SESSION | check SESSION --editor-ready | editor-failed SESSION | soak-next SESSION | soak-save SESSION --editor-ready | soak-restart SESSION | soak-check SESSION --editor-ready | forward-check SESSION LOCAL_PORT --editor-forwarded | cleanup SESSION");
const options = { timeout: 180_000, maxBuffer: 8 * 1024 * 1024 };
const quote = value => "'" + value.replaceAll("'", "'\\''") + "'";
const hostEnvironment = Object.fromEntries(Object.entries(process.env).filter(([key]) =>
  !key.startsWith("DOCKER_") && !key.startsWith("BUILDX_") && key !== "BUILDKIT_HOST"));

if (mode === "prepare") {
  const memory = process.env.DOCKAIR_IDE_MEMORY ?? "2g";
  assert.match(memory, /^(512m|1g|2g|4g)$/,
    "DOCKAIR_IDE_MEMORY must be 512m, 1g, 2g or 4g");
  const extensionsRoot = join(homedir(), ".vscode/extensions");
  const extension = (await readdir(extensionsRoot)).filter(name =>
    name.startsWith("ms-vscode-remote.remote-containers-")).sort((a, b) => b.localeCompare(a, undefined, { numeric: true }))[0];
  assert.ok(extension, "install VS Code's Dev Containers extension before this manual check");
  const directory = await mkdtemp("/private/tmp/dockair-ide-");
  await chmod(directory, 0o700);
  const session = {
    directory, workspace: join(directory, "dockair-workspace"), socket: join(directory, "docker.sock"),
    dataDir: join(directory, "state"), dockerConfig: join(directory, "docker-config"),
    codeData: join(directory, "code-data"), codeExtensions: join(directory, "code-extensions"),
    dockerWrapper: join(directory, "docker"), extension,
    initImage: process.env.DOCKAIR_INIT_IMAGE ?? null,
    protocolVersion: 3,
    proofLines: stages.map(stage => "ide-" + stage + "-ok:" + randomBytes(8).toString("hex")),
    checkpoints: [],
  };
  session.imagePrefix = "vsc-dockair-workspace-" + createHash("sha256").update(session.workspace).digest("hex");
  const manifest = join(directory, "session.json");
  const environment = { ...hostEnvironment, DOCKER_HOST: "unix://" + session.socket, DOCKER_CONFIG: session.dockerConfig, DOCKER_BUILDKIT: "1" };
  for (const path of [session.workspace, session.dockerConfig, join(session.dockerConfig, "cli-plugins"),
    join(session.codeData, "User"), session.codeExtensions]) await mkdir(path, { recursive: true, mode: 0o700 });
  await cp(join(example, "build/.devcontainer"), join(session.workspace, ".devcontainer"), { recursive: true });
  const configurationPath = join(session.workspace, ".devcontainer/devcontainer.json");
  const configuration = JSON.parse(await readFile(configurationPath, "utf8"));
  if (process.env.DOCKAIR_IDE_FORWARD === "1") {
    configuration.forwardPorts = [8123];
    configuration.portsAttributes = { "8123": { label: "DockAir forwarding proof", onAutoForward: "silent" } };
    session.forwarding = { guestPort: 8123, body: "ide-forward-ok:" + randomBytes(16).toString("hex") + "\n" };
  }
  // Client restart is a recovery control; it must not stop the guest.
  configuration.shutdownAction = "none";
  session.shutdownAction = configuration.shutdownAction;
  configuration.runArgs = configuration.runArgs.filter(argument => !argument.startsWith("--memory="));
  configuration.runArgs.push("--memory=" + memory);
  await writeFile(configurationPath, JSON.stringify(configuration, null, 2) + "\n");
  session.runArgs = configuration.runArgs;
  await symlink(join(extensionsRoot, extension), join(session.codeExtensions, extension));
  const find = async executable => {
    const result = await execute("/usr/bin/which", [executable], options);
    return result.stdout.trim();
  };
  const docker = await find("docker");
  const buildx = await find("docker-buildx");
  await symlink(buildx, join(session.dockerConfig, "cli-plugins/docker-buildx"));
  await writeFile(session.dockerWrapper, [
    "#!/bin/sh", "unset DOCKER_CONTEXT", "export DOCKER_BUILDKIT=1",
    "export DOCKER_HOST=" + quote(environment.DOCKER_HOST), "export DOCKER_CONFIG=" + quote(session.dockerConfig),
    "export DOCKAIR_DOCKER_BIN=" + quote(docker),
    "exec " + quote(process.execPath) + " " + quote(join(example, "../../scripts/docker-reconnect.mjs")) + ' "$@"', "",
  ].join("\n"), { mode: 0o700 });
  session.dockerReconnect = { script: join(example, "../../scripts/docker-reconnect.mjs"), timeoutSeconds: 30 };
  await writeFile(join(session.codeData, "User/settings.json"), JSON.stringify({
    "dev.containers.dockerPath": session.dockerWrapper,
    "dev.containers.logLevel": "debug",
    "security.workspace.trust.enabled": false,
    "extensions.ignoreRecommendations": true,
    "telemetry.telemetryLevel": "off",
    "update.mode": "none",
    "workbench.startupEditor": "none",
  }, null, 2));
  // Save the session before starting resources, allowing cleanup after any failure.
  await writeFile(manifest, JSON.stringify(session, null, 2), { mode: 0o600 });
  console.log("Session: " + manifest);
  try {
    await execute(dockair, ["start", "--data-dir", session.dataDir, "--socket", session.socket], { ...options, env: hostEnvironment });
    const result = await execute(process.execPath, [cli, "up", "--workspace-folder", session.workspace], { ...options, env: environment });
    const up = JSON.parse(result.stdout);
    assert.equal(up.outcome, "success");
    session.containerID = up.containerId;
    session.remoteWorkspace = up.remoteWorkspaceFolder;
    const [details] = JSON.parse((await execute(docker, ["inspect", session.containerID], { ...options, env: environment })).stdout);
    assert.equal(details.Config.Labels["devcontainer.local_folder"], session.workspace);
    assert.equal(details.State.Running, true);
    session.nativeStartedAt = details.State.StartedAt;
    session.image = details.Config.Image;
    assert.ok(session.image.startsWith(session.imagePrefix));
    if (session.forwarding) {
      await execute(docker, ["exec", session.containerID, "apk", "add", "--no-cache", "busybox-extras"], { ...options, env: environment });
      await execute(docker, ["exec", session.containerID, "sh", "-c",
        "mkdir -p /tmp/dockair-forward-proof && printf '%s' " + quote(session.forwarding.body)
          + " > /tmp/dockair-forward-proof/index.html && httpd -p 127.0.0.1:8123 -h /tmp/dockair-forward-proof"],
        { ...options, env: environment });
      assert.deepEqual(details.NetworkSettings.Ports, {});
    }
    session.codeArgs = ["--force-renderer-accessibility", "--user-data-dir", session.codeData, "--extensions-dir", session.codeExtensions,
      "--new-window", session.workspace];
    if (process.env.DOCKAIR_IDE_TIMER_CONTROL === "1") {
      session.codeArgs.unshift("--disable-background-timer-throttling");
    }
    if (process.env.DOCKAIR_IDE_API_PROBE === "1") {
      const probe = join(directory, "api-probe");
      await cp(join(example, "api-probe"), probe, { recursive: true });
      await symlink(probe, join(session.codeExtensions, "dockair-local-test.dockair-api-probe-0.0.1"));
      const authority = "dev-container+" + Buffer.from(JSON.stringify({ hostPath: session.workspace, localDocker: false })).toString("hex");
      session.codeArgs = session.codeArgs.slice(0, -1).concat(["--folder-uri", "vscode-remote://" + authority + session.remoteWorkspace]);
      session.apiProbe = { log: join(directory, "api-probe.jsonl"), seconds: 900 };
    }
    await writeFile(manifest, JSON.stringify(session, null, 2));
    console.log(JSON.stringify({ session: manifest, code, codeArgs: session.codeArgs, containerID: session.containerID }, null, 2));
    console.log("In the integrated guest terminal, write the terminal proof shown in docs/DEVCONTAINERS.md.");
    console.log("Append this line in the remote editor, save, wait for the dirty marker/save status to clear, then run checkpoint SESSION --editor-ready: " + session.proofLines[0]);
  } catch (error) {
    console.error("Preparation failed; clean up with: node examples/devcontainers/verify-ide.mjs cleanup " + manifest);
    throw error;
  }
} else {
  const manifest = process.argv[3];
  const session = JSON.parse(await readFile(manifest, "utf8"));
  assert.ok(session.directory.startsWith("/private/tmp/dockair-ide-"));
  assert.equal(manifest, join(session.directory, "session.json"));
  assert.equal(session.socket, join(session.directory, "docker.sock"));
  assert.equal(session.workspace, join(session.directory, "dockair-workspace"));
  assert.equal(session.dataDir, join(session.directory, "state"));
  assert.equal(session.dockerConfig, join(session.directory, "docker-config"));
  if (mode === "cleanup") {
    // A failed/cancelled API runner may already have stopped this private
    // gateway. Reopen only its recorded store so cleanup can be repeated.
    const env = { ...hostEnvironment };
    if (session.initImage) env.DOCKAIR_INIT_IMAGE = session.initImage;
    await execute(dockair, ["start", "--data-dir", session.dataDir, "--socket", session.socket], { ...options, env });
  }
  assert.equal(session.dockerWrapper, join(session.directory, "docker"));
  const environment = { ...hostEnvironment, DOCKER_HOST: "unix://" + session.socket, DOCKER_CONFIG: session.dockerConfig };
  const docker = async args => (await execute(session.dockerWrapper, args,
    { ...options, timeout: mode === "cleanup" ? options.timeout : 30_000, env: environment })).stdout;
  assert.equal(JSON.parse(await docker(["info", "--format", "{{json .}}"])).OperatingSystem, "DockAir on macOS");
  const saveSession = () => writeFile(manifest, JSON.stringify(session, null, 2), { mode: 0o600 });
  const editorReady = () => assert.equal(process.argv[4], "--editor-ready",
    "confirm Code has no dirty marker, pending save or connection error, then add --editor-ready; file contents alone do not prove editor responsiveness");
  const soakLines = () => session.soak?.checkpoints.map(checkpoint => checkpoint.line) ?? [];
  const verifyProof = async (count, extraLines = [], stage = stages[count - 1]) => {
    try {
      assert.equal(session.proofLines?.length, stages.length, "prepare a new session for the staged IDE check");
      const expected = terminalProof + [...session.proofLines.slice(0, count), ...extraLines].join("\n") + "\n";
      assert.equal(await readFile(join(session.workspace, "ide-proof.txt"), "utf8"), expected,
        "save the exact checkpoint lines in the remote editor before verification");
      assert.equal(await docker(["exec", session.containerID, "cat", session.remoteWorkspace + "/ide-proof.txt"]), expected);
      const [details] = JSON.parse(await docker(["inspect", session.containerID]));
      assert.equal(details.Config.Labels["devcontainer.local_folder"], session.workspace);
      assert.equal(details.State.Running, true);
      assert.equal(details.State.StartedAt, session.nativeStartedAt, "the guest must survive without container restart");
      const processes = await docker(["exec", session.containerID, "ps", "-o", "args"]);
      assert.ok(processes.includes(".vscode-server"), "VS Code server must be running in the guest");
    } catch (error) {
      delete session.verified;
      delete session.verifiedAt;
      if (session.soak) delete session.soak.verifiedAt;
      session.lastFailure = { stage, at: new Date().toISOString(), message: error.message };
      await saveSession();
      throw error;
    }
  };
  const restartGateway = async () => {
    await execute(dockair, ["stop", "--data-dir", session.dataDir, "--socket", session.socket], { ...options, env: hostEnvironment });
    const env = { ...hostEnvironment };
    if (session.initImage) env.DOCKAIR_INIT_IMAGE = session.initImage;
    await execute(dockair, ["start", "--data-dir", session.dataDir, "--socket", session.socket], { ...options, env });
    return new Date().toISOString();
  };
  if (mode === "forward-check") {
    assert.ok(session.forwarding, "prepare with DOCKAIR_IDE_FORWARD=1");
    assert.equal(process.argv[5], "--editor-forwarded", "confirm the Ports view shows guest port 8123 forwarded to this local port");
    const port = Number(process.argv[4]);
    assert.ok(Number.isInteger(port) && port >= 1024 && port <= 65535, "supply the localhost port observed in Code's Ports view");
    try {
      const [details] = JSON.parse(await docker(["inspect", session.containerID]));
      assert.equal(details.Config.Labels["devcontainer.local_folder"], session.workspace);
      assert.equal(details.State.Running, true);
      assert.equal(details.State.StartedAt, session.nativeStartedAt);
      assert.deepEqual(details.NetworkSettings.Ports, {}, "this check must use the editor tunnel without Docker published ports");
      assert.equal(await docker(["exec", session.containerID, "wget", "-qO-", "http://127.0.0.1:8123/"]), session.forwarding.body);
      const response = await fetch("http://127.0.0.1:" + port + "/", { signal: AbortSignal.timeout(10_000), redirect: "error" });
      assert.equal(response.status, 200);
      assert.equal(await response.text(), session.forwarding.body);
      session.forwarding.verifiedAt = new Date().toISOString();
      session.forwarding.localPort = port;
      delete session.forwarding.lastFailure;
      await saveSession();
      console.log("devcontainers-editor-forward-ok: guest loopback HTTP through Code's observed localhost tunnel; unchanged guest and no published ports");
    } catch (error) {
      delete session.forwarding.verifiedAt;
      session.forwarding.lastFailure = { at: new Date().toISOString(), message: error.message };
      await saveSession();
      throw error;
    }
  } else if (mode === "editor-failed") {
    delete session.verified;
    delete session.verifiedAt;
    if (session.soak) delete session.soak.verifiedAt;
    session.uiFailure = {
      stage: session.soak ? "soak-" + (session.soak.checkpoints.length + 1) : stages[session.checkpoints.length] ?? "check",
      at: new Date().toISOString(),
      message: "Operator observed unresolved dirty marker, pending save or connection error in Code",
    };
    session.lastFailure = session.uiFailure;
    await saveSession();
    console.log("ide-editor-failure-recorded: " + session.uiFailure.stage + "; completion flags cleared");
  } else if (mode === "checkpoint") {
    editorReady();
    const index = session.checkpoints?.length ?? 0;
    assert.ok(index < stages.length, "all checkpoints already recorded; run check SESSION");
    if (index === 1) {
      assert.ok(Date.now() - Date.parse(session.checkpoints[0].at) >= 60_000,
        "wait at least 60 seconds after the initial save before the repeated-save checkpoint");
    }
    if (index === 3) assert.ok(session.gatewayRestartedAt, "run restart-gateway SESSION before the reconnect checkpoint");
    if (index === 4) {
      assert.ok(Date.now() - Date.parse(session.checkpoints[3].at) >= 60_000,
        "wait at least 60 seconds after reconnect before the settled-save checkpoint");
    }
    await verifyProof(index + 1);
    session.checkpoints.push({ stage: stages[index], at: new Date().toISOString(), editorReady: true });
    await saveSession();
    console.log("ide-checkpoint-ok: " + stages[index]);
    if (index + 1 < stages.length) {
      const next = stages[index + 1];
      console.log(next === "repeat" ? "After at least 60 seconds, append and save the next line."
        : next === "reload" ? "Reload the window (or restart the isolated client), reopen the remote file, then append and save the next line."
          : next === "reconnect" ? "Run restart-gateway SESSION, reconnect VS Code to the same guest, then append and save the next line."
            : "After at least 60 seconds following reconnect, append and save the final line.");
      console.log("Next editor line: " + session.proofLines[index + 1]);
    }
  } else if (mode === "restart-gateway") {
    assert.deepEqual(session.checkpoints?.map(checkpoint => checkpoint.stage), stages.slice(0, 3),
      "record initial, repeat and reload checkpoints before restarting the gateway");
    assert.ok(!session.gatewayRestartedAt, "this session's gateway was already restarted");
    await verifyProof(3);
    session.gatewayRestartedAt = await restartGateway();
    await saveSession();
    console.log("Private gateway restarted. Reconnect VS Code, then save: " + session.proofLines[3]);
  } else if (mode === "check") {
    editorReady();
    assert.deepEqual(session.checkpoints?.map(checkpoint => checkpoint.stage), stages, "record all five IDE checkpoints first");
    assert.ok(session.checkpoints.every(checkpoint => checkpoint.editorReady), "prepare a fresh session with editor-ready observations for all five stages");
    assert.ok(session.gatewayRestartedAt);
    assert.ok(!session.soak?.pending, "save the pending soak challenge first");
    await verifyProof(stages.length, soakLines());
    session.verified = true;
    session.verifiedAt = new Date().toISOString();
    await saveSession();
    console.log("devcontainers-ide-ok: terminal, repeated editor saves, window reload, gateway reconnection and settled save; unchanged guest run");
  } else if (mode.startsWith("soak-")) {
    assert.deepEqual(session.checkpoints?.map(checkpoint => checkpoint.stage), stages, "complete all five IDE stages before the soak");
    assert.ok(session.checkpoints.every(checkpoint => checkpoint.editorReady), "prepare a fresh session with editor-ready observations for all five stages");
    assert.ok(session.gatewayRestartedAt);
    session.soak ??= { startedAt: new Date().toISOString(), checkpoints: [], restarts: [] };
    const soak = session.soak;
    if (mode === "soak-next") {
      if (!soak.pending) {
        await verifyProof(stages.length, soakLines(), "soak-next");
        soak.pending = { line: "ide-soak-" + (soak.checkpoints.length + 1) + "-ok:" + randomBytes(8).toString("hex"), issuedAt: new Date().toISOString() };
        delete soak.verifiedAt;
        await saveSession();
      }
      console.log("After at least 60 seconds from the last checkpoint (or soak start), append/save: " + soak.pending.line);
    } else if (mode === "soak-save") {
      editorReady();
      assert.ok(soak.pending, "issue a fresh challenge with soak-next SESSION");
      const previous = soak.checkpoints.at(-1)?.at ?? soak.startedAt;
      assert.ok(Date.now() - Date.parse(previous) >= 60_000, "wait at least 60 seconds between soak saves");
      await verifyProof(stages.length, [...soakLines(), soak.pending.line], "soak-" + (soak.checkpoints.length + 1));
      soak.checkpoints.push({ ...soak.pending, at: new Date().toISOString(), editorReady: true });
      delete soak.pending;
      await saveSession();
      console.log("ide-soak-save-ok: " + soak.checkpoints.length);
    } else if (mode === "soak-restart") {
      assert.ok(!soak.pending, "save the pending challenge before restarting");
      assert.ok(soak.checkpoints.length > 0, "record a soak save before restarting");
      assert.ok(soak.restarts.at(-1)?.afterRound !== soak.checkpoints.length, "record a new editor save between restarts");
      await verifyProof(stages.length, soakLines(), "soak-restart");
      soak.restarts.push({ afterRound: soak.checkpoints.length, at: await restartGateway() });
      delete soak.verifiedAt;
      await saveSession();
      console.log("Private gateway restarted for soak; reconnect Code, then run soak-next SESSION.");
    } else {
      editorReady();
      assert.ok(!soak.pending, "save the pending challenge before final verification");
      assert.ok(soak.checkpoints.length >= 6, "record at least six spaced fresh soak saves");
      assert.ok(soak.checkpoints.every(checkpoint => checkpoint.editorReady), "each soak save needs an editor-ready observation");
      const last = soak.checkpoints.at(-1);
      assert.ok(Date.parse(last.at) - Date.parse(soak.startedAt) >= 600_000, "the final fresh save must be at least ten minutes after soak start");
      assert.ok(soak.restarts.length >= 2, "restart the private gateway at least twice during the soak");
      assert.ok(Date.parse(last.issuedAt) > Date.parse(soak.restarts.at(-1).at), "issue the final challenge after the last gateway restart");
      assert.ok(Date.parse(last.at) - Date.parse(soak.restarts.at(-1).at) >= 60_000, "the final save must settle at least 60 seconds after the last restart");
      await verifyProof(stages.length, soakLines(), "soak-check");
      soak.verifiedAt = new Date().toISOString();
      await saveSession();
      console.log("devcontainers-ide-soak-ok: at least ten minutes, six fresh spaced saves, two gateway restarts; unchanged guest run");
    }
  } else {
    // Select only this workspace's containers, including a partial failed startup.
    const ids = (await docker(["ps", "-aq", "--filter", "label=devcontainer.local_folder=" + session.workspace])).trim().split(/\s+/).filter(Boolean);
    for (const id of ids) {
      await docker(["rm", "--force", "--volumes", id]);
    }
    // rm --volumes removes anonymous volumes; Code's named cache remains.
    // This endpoint uses only the recorded disposable fixture's private store.
    const volumes = (await docker(["volume", "ls", "--format", "{{.Name}}"])).trim().split(/\s+/).filter(Boolean);
    for (const volume of volumes) await docker(["volume", "rm", volume]);
    const built = (await docker(["image", "ls", "--format", "{{.Repository}}:{{.Tag}}"]))
      .trim().split(/\s+/).filter(reference => reference.startsWith(session.imagePrefix + ":"));
    for (const image of new Set(built)) await docker(["image", "rm", image]);
    await execute(dockair, ["stop", "--data-dir", session.dataDir, "--socket", session.socket], { ...options, env: hostEnvironment });
    console.log("IDE test containers, private named volumes, image tags and private gateway removed; profile and proof files retained in " + session.directory);
  }
}

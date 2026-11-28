// A manual VS Code check uses an isolated profile and private DockAir gateway.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { appendFile, cp, mkdir, mkdtemp, readFile, readdir, stat, symlink, writeFile, chmod } from "node:fs/promises";
import { createHash, randomBytes } from "node:crypto";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { promisify } from "node:util";
import { fileURLToPath } from "node:url";
import { availableLoopbackPort } from "./verify-ide-forwarding.mjs";
import { prepareSourceControl } from "./verify-ide-scm.mjs";
import { prepareRebuild, captureRebuildInventory, cleanRebuild, editorEnvironment } from "./verify-ide-rebuild.mjs";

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
const hostEnvironment = process.argv.some(value => ["--forward-db", "--stop-compose"].includes(value)) ? editorEnvironment(process.env) : Object.fromEntries(Object.entries(process.env).filter(([key]) =>
  !key.startsWith("DOCKER_") && !key.startsWith("BUILDX_") && key !== "BUILDKIT_HOST"));

if (mode === "prepare") {
  const flags = process.argv.slice(3);
  const compose = flags[0] === "--compose";
  const rebuild = flags.includes("--rebuild");
  const scm = flags.includes("--scm");
  const nonRoot = flags.includes("--non-root") || scm;
  const nodeDebug = flags.includes("--debug");
  const forward = flags.includes("--forward");
  const forwardDB = flags.includes("--forward-db");
  const stopCompose = flags.includes("--stop-compose");
  const formatter = flags.includes("--formatter");
  assert.ok(flags.length === new Set(flags).size && (rebuild ? flags.length === (compose ? 2 : 1)
    : forwardDB || stopCompose ? compose && flags.length === 2
    : !flags.length || compose && flags.slice(1).every(flag => ["--non-root", "--debug", "--forward", "--formatter", "--scm"].includes(flag))),
  "usage: verify-ide.mjs prepare [--rebuild | --compose --rebuild | --compose --forward-db | --compose --stop-compose | --compose [--non-root] [--debug] [--forward] [--formatter] [--scm]]");
  if (rebuild) {
    assert.ok(!process.env.DOCKAIR_INIT_IMAGE, "use stock Apple Container for Rebuild Container");
    await execute("/usr/bin/codesign", ["--verify", "--strict", dockair], options);
    hostEnvironment.DOCKAIR_DEFAULT_NETWORK_ANCHOR = "0";
  }
  if (scm) assert.ok(!process.env.DOCKAIR_INIT_IMAGE, "use stock Apple Container for the Source Control case");
  if (forward || forwardDB) assert.ok(!process.env.DOCKAIR_INIT_IMAGE, "use stock Apple Container for the forwarding case");
  if (formatter) assert.ok(!process.env.DOCKAIR_INIT_IMAGE, "use stock Apple Container for the remote formatter case");
  const memory = process.env.DOCKAIR_IDE_MEMORY ?? "2g";
  assert.match(memory, /^(512m|1g|2g|4g)$/,
    "DOCKAIR_IDE_MEMORY must be 512m, 1g, 2g or 4g");
  const extensionsRoot = join(homedir(), ".vscode/extensions");
  const extension = (await readdir(extensionsRoot)).filter(name =>
    name.startsWith("ms-vscode-remote.remote-containers-")).sort((a, b) => b.localeCompare(a, undefined, { numeric: true }))[0];
  assert.ok(extension, "install VS Code's Dev Containers extension before this manual check");
  const find = async name => (await execute("/usr/bin/which", [name], options)).stdout.trim();
  const [docker, buildx, composeBinary] = await Promise.all([find("docker"), find("docker-buildx"), compose && find("docker-compose")]);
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
  if (!rebuild || compose) await cp(join(example, compose ? "../compose-development/.devcontainer" : "build/.devcontainer"),
    join(session.workspace, ".devcontainer"), { recursive: true });
  if (compose) {
    session.composeProject = "dockair-ide-" + createHash("sha256").update(session.workspace).digest("hex").slice(0, 12);
    session.editorMemoryBytes = Number.parseInt(memory, 10) * (memory.endsWith("g") ? 1024 ** 3 : 1024 ** 2);
    for (const file of ["Dockerfile", "app.py", "message.txt"]) {
      await cp(join(example, "../compose-development", file), join(session.workspace, file));
    }
    const yaml = await readFile(join(example, "../compose-development/compose.yaml"), "utf8");
    await writeFile(join(session.workspace, "compose.yaml"), "name: " + session.composeProject + "\n" + yaml);
    if (scm) {
      await appendFile(join(session.workspace, "Dockerfile"), "\nRUN apk add --no-cache git\n");
      session.scm = await prepareSourceControl(session.workspace);
    }
    if (nodeDebug) {
      session.nodeDebug = true;
      await appendFile(join(session.workspace, "Dockerfile"), "\nRUN apk add --no-cache nodejs\n");
      await mkdir(join(session.workspace, ".vscode"), { mode: 0o700 });
      await cp(join(example, "node-debug/launch.json"), join(session.workspace, ".vscode/launch.json"));
      await cp(join(example, "node-debug/orders.cjs"), join(session.workspace, "orders.cjs"));
    }
    if (process.env.DOCKAIR_IDE_MEMORY) {
      const editorFile = join(session.workspace, ".devcontainer/compose.editor.yaml");
      const editorYaml = await readFile(editorFile, "utf8");
      assert.match(editorYaml, /mem_limit: 2g\b/);
      await writeFile(editorFile, editorYaml.replace("mem_limit: 2g", "mem_limit: " + memory));
    }
  }
  if (rebuild) session.rebuild = await prepareRebuild(session.workspace, compose);
  const configurationPath = join(session.workspace, ".devcontainer/devcontainer.json");
  const configuration = JSON.parse(await readFile(configurationPath, "utf8"));
  if (forwardDB || stopCompose) {
    if (stopCompose) {
      assert.ok(!process.env.DOCKAIR_INIT_IMAGE, "use stock Apple Container for the editor shutdown case");
      configuration.shutdownAction = "stopCompose";
    } else {
      session.forwardedDatabase = { host: "db", port: 5432, psql: await find("psql") };
      configuration.forwardPorts = ["db:5432"];
      configuration.portsAttributes = { "db:5432": { label: "PostgreSQL", requireLocalPort: true, onAutoForward: "silent" } };
    }
    const password = randomBytes(24).toString("hex");
    await appendFile(join(session.workspace, ".devcontainer/compose.editor.yaml"), [
      "    build: !reset null", "    image: mcr.microsoft.com/devcontainers/base:alpine3.22",
      "    pull_policy: never", "    ports: !reset []", "    command: [sleep, infinity]",
      "    healthcheck:", "      disable: true", "  db:", "    pull_policy: never",
      "    environment:", "      POSTGRES_PASSWORD: " + JSON.stringify(password), "",
    ].join("\n"));
    await writeFile(configurationPath, JSON.stringify(configuration, null, 2) + "\n");
  }
  if (formatter) {
    session.formatter = { id: "esbenp.prettier-vscode", version: "12.4.0" };
    const { id, version } = session.formatter;
    configuration.customizations ??= {};
    configuration.customizations.vscode ??= {};
    (configuration.customizations.vscode.extensions ??= []).push(id + "@" + version);
    await writeFile(join(session.workspace, ".prettierrc.json"), JSON.stringify({ singleQuote: true, semi: false }));
    await writeFile(configurationPath, JSON.stringify(configuration, null, 2) + "\n");
  }
  if (forward) {
    const port = await availableLoopbackPort();
    session.editorForwardPort = port;
    configuration.forwardPorts = [port];
    configuration.portsAttributes = { [port]: { label: "DockAir HTTP proof", requireLocalPort: true, onAutoForward: "silent" } };
    const app = "verify-ide-forward-app.py";
    await cp(join(example, app), join(session.workspace, ".devcontainer", app));
    const command = ["python3", "/app/.devcontainer/" + app, String(port)];
    await appendFile(join(session.workspace, ".devcontainer/compose.editor.yaml"),
      "    ports: !reset []\n    command: " + JSON.stringify(command) + "\n");
    await writeFile(configurationPath, JSON.stringify(configuration, null, 2) + "\n");
  }
  if (nonRoot) {
    const uid = process.getuid();
    assert.ok(Number.isSafeInteger(uid) && uid > 0, "run the editor fixture as a non-root macOS user");
    session.editorUser = { name: "developer", uid };
    // The private bind-mounted checkout belongs to this Mac user. Apple does not
    // rewrite container UIDs and the Dev Containers CLI skips UID updates on macOS.
    await appendFile(join(session.workspace, "Dockerfile"),
      "\nRUN addgroup -S developer && adduser -D -u " + uid + " -G developer developer\n");
    configuration.remoteUser = session.editorUser.name;
    assert.equal(configuration.updateRemoteUserUID, false);
    await writeFile(configurationPath, JSON.stringify(configuration, null, 2) + "\n");
  }
  if (!compose && process.env.DOCKAIR_IDE_FORWARD === "1") {
    configuration.forwardPorts = [8123];
    configuration.portsAttributes = { "8123": { label: "DockAir forwarding proof", onAutoForward: "silent" } };
    session.forwarding = { guestPort: 8123, body: "ide-forward-ok:" + randomBytes(16).toString("hex") + "\n" };
  }
  // Client restart is a recovery control; it must not stop the guest.
  if (!compose) {
    configuration.shutdownAction = "none";
    configuration.runArgs = configuration.runArgs.filter(argument => !argument.startsWith("--memory="));
    configuration.runArgs.push("--memory=" + memory);
    await writeFile(configurationPath, JSON.stringify(configuration, null, 2) + "\n");
    session.runArgs = configuration.runArgs;
  }
  assert.equal(configuration.shutdownAction, stopCompose ? "stopCompose" : "none");
  session.shutdownAction = configuration.shutdownAction;
  await symlink(join(extensionsRoot, extension), join(session.codeExtensions, extension));
  await symlink(buildx, join(session.dockerConfig, "cli-plugins/docker-buildx"));
  if (compose) {
    await symlink(composeBinary, join(session.dockerConfig, "cli-plugins/docker-compose"));
    session.composeWrapper = join(directory, "docker-compose");
    await writeFile(session.composeWrapper, "#!/bin/sh\nexec " + quote(session.dockerWrapper) + ' compose "$@"\n', { mode: 0o700 });
  }
  await writeFile(session.dockerWrapper, [
    "#!/bin/sh", "unset DOCKER_CONTEXT", "export DOCKER_BUILDKIT=1",
    "export DOCKER_HOST=" + quote(environment.DOCKER_HOST), "export DOCKER_CONFIG=" + quote(session.dockerConfig),
    "export DOCKAIR_DOCKER_BIN=" + quote(docker),
    "exec " + quote(process.execPath) + " " + quote(join(example, "../../scripts/docker-reconnect.mjs")) + ' "$@"', "",
  ].join("\n"), { mode: 0o700 });
  session.dockerReconnect = { script: join(example, "../../scripts/docker-reconnect.mjs"), timeoutSeconds: 30 };
  await writeFile(join(session.codeData, "User/settings.json"), JSON.stringify({
    "dev.containers.dockerPath": session.dockerWrapper,
    ...(compose && { "dev.containers.dockerComposePath": session.composeWrapper }),
    "dev.containers.logLevel": "debug",
    ...((formatter || scm || rebuild || forwardDB || stopCompose) && { "dev.containers.copyGitConfig": false, "dev.containers.gitCredentialHelperConfigLocation": "none",
      "dev.containers.dockerCredentialHelper": false, "dev.containers.githubCLILoginWithToken": false }),
    ...(scm && { "git.openRepositoryInParentFolders": "never", "git.autofetch": false }),
    ...((forward || forwardDB || stopCompose) && { "remote.autoForwardPorts": false }),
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
    if (rebuild) {
      const scopedDocker = async args => (await execute(session.dockerWrapper, args, { ...options, env: environment })).stdout;
      session.rebuild.baseline = await captureRebuildInventory(scopedDocker);
      // Keep the baseline even if a cached-image precondition fails.
      await writeFile(manifest, JSON.stringify(session, null, 2));
      await scopedDocker(["image", "inspect", session.rebuild.base]);
      if (compose) {
        await scopedDocker(["image", "inspect", "postgres:17.6-alpine"]);
        const project = session.composeProject;
        const baseline = session.rebuild.baseline;
        assert.deepEqual(baseline.containers, []);
        assert.ok(!baseline.volumes.includes(project + "_database"));
        assert.ok(!baseline.networks.some(row => row.endsWith(" " + project + "_default")));
        assert.ok(!baseline.images.some(row => row.split(" ")[1].replace(/^docker\.io\/library\//, "").startsWith(project + "-app:")));
        session.rebuild.ownsComposeProject = true;
      }
    }
    if (compose || rebuild) {
      session.remoteWorkspace = configuration.workspaceFolder;
    } else {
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
    }
    session.codeArgs = ["--force-renderer-accessibility", "--user-data-dir", session.codeData, "--extensions-dir", session.codeExtensions,
      "--new-window", session.workspace];
    if (process.env.DOCKAIR_IDE_TIMER_CONTROL === "1") {
      session.codeArgs.unshift("--disable-background-timer-throttling");
    }
    if (compose || rebuild || process.env.DOCKAIR_IDE_API_PROBE === "1") {
      const probe = join(directory, "api-probe");
      await cp(join(example, "api-probe"), probe, { recursive: true });
      await symlink(probe, join(session.codeExtensions, "dockair-local-test.dockair-api-probe-0.0.1"));
      const authority = "dev-container+" + Buffer.from(JSON.stringify({ hostPath: session.workspace, localDocker: false })).toString("hex");
      session.codeArgs = session.codeArgs.slice(0, -1).concat(["--folder-uri", "vscode-remote://" + authority + session.remoteWorkspace]);
      if (compose || rebuild) {
        await writeFile(join(probe, "compose.json"), JSON.stringify({ authority, path: session.remoteWorkspace,
          editorUser: session.editorUser, nodeDebug: session.nodeDebug, formatter: session.formatter, scm: session.scm, stopCompose,
          ...(rebuild && { rebuild: { before: session.rebuild.before, after: session.rebuild.after } }) }));
      } else {
        session.apiProbe = { log: join(directory, "api-probe.jsonl"), seconds: 900 };
      }
    }
    await writeFile(manifest, JSON.stringify(session, null, 2));
    console.log(JSON.stringify({ session: manifest, code, codeArgs: session.codeArgs, containerID: session.containerID }, null, 2));
    if (compose || rebuild) {
      console.log("Run this fresh checkout in the isolated editor: node examples/devcontainers/verify-ide-api.mjs run " + manifest);
    } else {
      console.log("In the integrated guest terminal, write the terminal proof shown in docs/DEVCONTAINERS.md.");
      console.log("Append this line in the remote editor, save, wait for the dirty marker/save status to clear, then run checkpoint SESSION --editor-ready: " + session.proofLines[0]);
    }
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
    if (session.rebuild) env.DOCKAIR_DEFAULT_NETWORK_ANCHOR = "0";
    if (session.composeProject && !session.rebuild) {
      const args = ["--data-dir", session.dataDir, "--socket", session.socket];
      const socket = await stat(session.socket).catch(error => {
        if (error.code !== "ENOENT") throw error;
      });
      if (socket?.isSocket()) await execute(dockair, ["stop", ...args], { ...options, env });
      // A normal gateway leaves the shared bridge anchor running. This restart
      // retires it only if its labels and /config mount identify our store.
      env.DOCKAIR_DEFAULT_NETWORK_ANCHOR = "0";
    }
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
    if (session.composeProject && (!session.rebuild || session.rebuild.ownsComposeProject)) {
      assert.equal(session.composeProject, "dockair-ide-" + createHash("sha256").update(session.workspace).digest("hex").slice(0, 12));
      const project = ["--filter", "label=com.docker.compose.project=" + session.composeProject];
      const ids = (await docker(["ps", "-aq", ...project])).trim().split(/\s+/).filter(Boolean);
      const images = new Set();
      for (const id of ids) {
        const [entry] = JSON.parse(await docker(["inspect", id]));
        if (entry.Config.Labels["com.docker.compose.service"] === "app") images.add(entry.Config.Image);
        // VS Code can start an extra project container from a generated override.
        // The checkout's original Compose file cannot enumerate that override.
        await docker(["rm", "--force", "--volumes", id]);
      }
      await docker(["compose", "-p", session.composeProject, "-f", join(session.workspace, "compose.yaml"),
        "down", "--timeout", "1", "--volumes", ...(session.rebuild ? [] : ["--rmi", "local"])]);
      if (!session.rebuild) {
        for (const image of images) {
          if (!image.includes(session.composeProject) && image.includes(session.imagePrefix)) await docker(["image", "rm", image]);
        }
      }
      assert.equal((await docker(["ps", "-aq", ...project])).trim(), "");
      assert.equal((await docker(["network", "ls", "-q", ...project])).trim(), "");
      assert.equal((await docker(["volume", "ls", "-q", ...project])).trim(), "");
    }
    // Select only this workspace's containers, including a partial failed startup.
    const ids = (await docker(["ps", "-aq", "--filter", "label=devcontainer.local_folder=" + session.workspace])).trim().split(/\s+/).filter(Boolean);
    for (const id of ids) {
      await docker(["rm", "--force", "--volumes", id]);
    }
    // rm --volumes removes anonymous volumes; Code's named cache remains.
    // This endpoint uses only the recorded disposable fixture's private store.
    const volumes = (await docker(["volume", "ls", "--format", "{{.Name}}"])).trim().split(/\s+/).filter(Boolean);
    for (const volume of volumes) {
      if (!session.rebuild || volume === "vscode" && session.rebuild.baseline && !session.rebuild.baseline.volumes.includes("vscode")) {
        await docker(["volume", "rm", volume]);
      }
    }
    const built = (await docker(["image", "ls", "--format", "{{.Repository}}:{{.Tag}}"]))
      .trim().split(/\s+/).filter(reference => reference.startsWith(session.imagePrefix + ":"));
    const stopGateway = () => execute(dockair, ["stop", "--data-dir", session.dataDir, "--socket", session.socket],
      { ...options, env: hostEnvironment });
    if (session.rebuild) {
      try {
        if (session.rebuild.baseline) {
          session.rebuild.cleanup = await cleanRebuild(session, docker);
          await saveSession();
        }
      } finally { await stopGateway(); }
    } else {
      for (const image of new Set(built)) await docker(["image", "rm", image]);
      await stopGateway();
    }
    console.log("IDE test containers, private named volumes, image tags and private gateway removed; profile and proof files retained in " + session.directory);
  }
}

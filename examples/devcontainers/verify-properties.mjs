// devcontainer.json property matrix for Dev Containers CLI 0.89.0 on a private DockAir gateway.
// Each scenario sets many properties at once and checks their effect inside the container, so one
// run covers the properties docs/DEVCONTAINERS.md lists as working. Only cached base images are used.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdir, readFile, symlink, writeFile } from "node:fs/promises";
import { connect, createServer } from "node:net";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const execute = promisify(execFile);
const [root, binary] = process.argv.slice(2);
assert.ok(root?.startsWith("/private/tmp/dockair-test-") && binary?.startsWith("/"));
const socket = join(root, "docker.sock");
const token = randomUUID().slice(0, 8);
const owner = "test.dockair.properties";
const base = "mcr.microsoft.com/devcontainers/base:alpine3.22";
const host = Object.fromEntries(["PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_ALL"]
  .filter(key => process.env[key]).map(key => [key, process.env[key]]));
const env = { ...host, HOME: join(root, "home"), DOCKER_CONFIG: join(root, "docker"),
  DOCKER_HOST: "unix://" + socket, DOCKER_BUILDKIT: "1", TMPDIR: join(root, "tmp"),
  DOCKAIR_PROBE_LOCAL: "local-" + token };
for (const dir of [env.HOME, env.DOCKER_CONFIG, env.TMPDIR]) await mkdir(dir, { mode: 0o700 });
const plugins = join(env.DOCKER_CONFIG, "cli-plugins");
await mkdir(plugins);
await symlink(process.env.DOCKAIR_TEST_BUILDX_PATH, join(plugins, "docker-buildx"));
assert.ok(process.env.DOCKAIR_TEST_COMPOSE_PATH, "docker-compose was not found on PATH");
await symlink(process.env.DOCKAIR_TEST_COMPOSE_PATH, join(plugins, "docker-compose"));

const cli = fileURLToPath(new URL("node_modules/@devcontainers/cli/devcontainer.js", import.meta.url));
const opts = { env, timeout: 600_000, maxBuffer: 32 * 1024 * 1024 };
const docker = async args => (await execute("docker", args, opts)).stdout;
const dev = async (workspace, action, args = []) => (await execute(process.execPath, [cli, action,
  "--workspace-folder", workspace, "--user-data-folder", join(root, "client-data"), ...args],
  { ...opts, cwd: workspace })).stdout;
const up = async (workspace, args = []) => {
  const result = JSON.parse((await dev(workspace, "up", args)).trim().split("\n").at(-1));
  assert.equal(result.outcome, "success", JSON.stringify(result));
  return result;
};
const inside = async (workspace, command) => dev(workspace, "exec", ["sh", "-c", command]);
const gateway = async action => execute(binary, [action, "--data-dir", join(root, "state"), "--socket", socket],
  { ...opts, env: { ...host, DOCKAIR_DEFAULT_NETWORK_ANCHOR: "0" } });
const json = value => JSON.stringify(value, null, 2);
const write = async (path, text, mode) => {
  await mkdir(join(path, ".."), { recursive: true });
  await writeFile(path, text, mode ? { mode } : undefined);
};
async function freePort() {
  const server = createServer();
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address();
  await new Promise(resolve => server.close(resolve));
  return port;
}
const reaches = (port, attempts = 40) => new Promise((resolve, reject) => {
  const attempt = left => {
    const client = connect({ host: "127.0.0.1", port }, () => client.end(() => resolve()));
    client.on("error", error => left > 0 ? setTimeout(() => attempt(left - 1), 250) : reject(error));
  };
  attempt(attempts);
});
// /proc/PID/status capability bits: CAP_NET_ADMIN 12, CAP_SYS_PTRACE 19.
const hasCapability = (status, bit) => (BigInt("0x" + status.match(/CapBnd:\s*([0-9a-f]+)/)[1]) >> BigInt(bit)) & 1n;
const memTotalGiB = meminfo => Number(meminfo.match(/MemTotal:\s*(\d+) kB/)[1]) / 1024 / 1024;
const owned = async () => (await docker(["ps", "-aq", "--filter", "label=" + owner + "=" + token]))
  .split(/\s+/).filter(Boolean);
const images = async () => new Set((await docker(["image", "ls", "--format", "{{.Repository}}:{{.Tag}}"]))
  .split("\n").filter(Boolean));

// A local Feature contributing every metadata property a Feature may set.
async function feature(directory, id, extra = {}) {
  await write(join(directory, id, "devcontainer-feature.json"), json({
    id, version: "1.0.0", name: "DockAir " + id,
    containerEnv: { ["DOCKAIR_FEATURE_" + id.toUpperCase()]: token },
    ...extra,
  }));
  await write(join(directory, id, "install.sh"), [
    "#!/bin/sh", "set -eu",
    `printf '#!/bin/sh\\necho ${id}-${token}\\n' > /usr/local/bin/dockair-${id}`,
    `chmod 755 /usr/local/bin/dockair-${id}`,
    `printf '#!/bin/sh\\ntouch /tmp/dockair-entrypoint-ran\\nexec "$@"\\n' > /usr/local/share/dockair-${id}-entry.sh`,
    `chmod 755 /usr/local/share/dockair-${id}-entry.sh`,
  ].join("\n") + "\n", 0o755);
}

// CLI 0.89.0 getProjectName: basename(workspace) + "_devcontainer" for a .devcontainer compose file.
const composeProject = "compose_devcontainer";
const networks = [];
let before;
await gateway("start");
try {
  before = await images();
  assert.equal(JSON.parse(await docker(["info", "--format", "{{json .}}"])).OperatingSystem, "DockAir on macOS");

  // 1. Image config: container settings, runArgs, mounts, ports, variables and tool-only keys.
  const props = join(root, "properties");
  const network = "dockair-props-" + token;
  networks.push(network);
  const [appPort, mappedPort] = [await freePort(), await freePort()];
  await write(join(props, "shared/readme"), "shared-" + token + "\n");
  await write(join(props, "run.env"), "DOCKAIR_ENV_FILE=env-file-" + token + "\n");
  await write(join(props, "lifecycle.log"), "", 0o666);
  const secrets = join(root, "secrets.json");
  await writeFile(secrets, json({ DOCKAIR_SECRET: "secret-" + token }));
  // A literal path: `set-up` reads hooks from the container label without substituting variables.
  const log = "/srv/work/lifecycle.log";
  await write(join(props, ".devcontainer/devcontainer.json"), json({
    $schema: "https://raw.githubusercontent.com/devcontainers/spec/main/schemas/devContainer.schema.json",
    name: "DockAir properties", image: base,
    containerEnv: { DOCKAIR_ENV: "container", DOCKAIR_LOCAL: "${localEnv:DOCKAIR_PROBE_LOCAL}",
      DOCKAIR_DEFAULTED: "${localEnv:DOCKAIR_UNSET_PROBE:fallback}", DOCKAIR_ID: "${devcontainerId}",
      DOCKAIR_WS: "${containerWorkspaceFolder}", DOCKAIR_BASENAME: "${localWorkspaceFolderBasename}" },
    remoteEnv: { DOCKAIR_REMOTE: "${containerEnv:DOCKAIR_ENV}-remote" },
    containerUser: "vscode", remoteUser: "vscode", updateRemoteUserUID: true, userEnvProbe: "loginInteractiveShell",
    workspaceMount: "source=${localWorkspaceFolder},target=/srv/work,type=bind", workspaceFolder: "/srv/work",
    mounts: [
      "source=${localWorkspaceFolder}/shared,target=/mnt/ro,type=bind,readonly",
      { type: "volume", source: "dockair-cache-${devcontainerId}", target: "/mnt/cache" },
      "type=tmpfs,target=/mnt/scratch",
    ],
    runArgs: ["--network=" + network, "--cap-add=NET_ADMIN", "--add-host=dockair-host:host-gateway",
      "--env-file=${localWorkspaceFolder}/run.env", "--shm-size=128m", "--hostname=devbox",
      "--label=" + owner + "=" + token, "--memory=1536m"],
    init: true, privileged: false, capAdd: ["SYS_PTRACE"], securityOpt: ["seccomp=unconfined", "apparmor=unconfined"],
    appPort: [appPort, `127.0.0.1:${mappedPort}:8080`], overrideCommand: true, shutdownAction: "none",
    forwardPorts: [3000, "db:5432"], portsAttributes: { 3000: { label: "app" } },
    otherPortsAttributes: { onAutoForward: "silent" }, customizations: { vscode: { extensions: ["dbaeumer.vscode-eslint"] } },
    secrets: { DOCKAIR_SECRET: { description: "verification token" } },
    hostRequirements: { cpus: 6, memory: "3gb", storage: "32gb" }, dockairUnknownProperty: true,
    initializeCommand: ["sh", "-c", `echo initialize >> '\${localWorkspaceFolder}/lifecycle.log' && `
      + `(docker network inspect ${network} >/dev/null 2>&1 || docker network create ${network} >/dev/null)`],
    onCreateCommand: `echo "onCreate $DOCKAIR_SECRET" >> ${log}`,
    updateContentCommand: ["sh", "-c", `echo updateContent >> ${log}`],
    postCreateCommand: { a: `echo postCreate-a >> ${log}`, b: ["sh", "-c", `echo postCreate-b >> ${log}`] },
    postStartCommand: `echo postStart >> ${log}`,
    postAttachCommand: `echo postAttach >> ${log}`,
    waitFor: "updateContentCommand",
  }));
  const lifecycle = async () => (await readFile(join(props, "lifecycle.log"), "utf8")).trim().split("\n");
  const count = (lines, entry) => lines.filter(line => line === entry).length;

  const first = await up(props, ["--secrets-file", secrets]);
  assert.equal(first.remoteUser, "vscode");
  assert.equal(first.remoteWorkspaceFolder, "/srv/work");
  let lines = await lifecycle();
  assert.deepEqual(lines.slice(0, 3), ["initialize", "onCreate secret-" + token, "updateContent"]);
  assert.deepEqual(lines.slice(3, 5).sort(), ["postCreate-a", "postCreate-b"]);
  assert.deepEqual(lines.slice(5), ["postStart", "postAttach"]);

  const env1 = (await inside(props, "printf '%s|' \"$(id -un)\" \"$PWD\" \"$DOCKAIR_ENV\" \"$DOCKAIR_REMOTE\" "
    + "\"$DOCKAIR_LOCAL\" \"$DOCKAIR_DEFAULTED\" \"$DOCKAIR_WS\" \"$DOCKAIR_BASENAME\" \"$DOCKAIR_ENV_FILE\" "
    + "\"$(hostname)\" \"${#DOCKAIR_ID}\"")).split("|");
  assert.deepEqual(env1.slice(0, 11), ["vscode", "/srv/work", "container", "container-remote", "local-" + token,
    "fallback", "/srv/work", "properties", "env-file-" + token, "devbox", "52"]);
  const [inspection] = JSON.parse(await docker(["inspect", first.containerId]));
  assert.equal(inspection.Config.User, "vscode");
  assert.equal(inspection.Config.Labels[owner], token);
  assert.equal(inspection.Config.Labels["devcontainer.local_folder"], props);
  const metadata = JSON.parse(inspection.Config.Labels["devcontainer.metadata"]);
  assert.ok(metadata.some(entry => entry.customizations?.vscode?.extensions?.includes("dbaeumer.vscode-eslint")));
  assert.ok(metadata.some(entry => entry.hostRequirements?.cpus === 6));
  assert.equal(inspection.HostConfig.Init, true);
  assert.deepEqual(inspection.HostConfig.SecurityOpt.sort(), ["apparmor=unconfined", "seccomp=unconfined"]);
  assert.equal(inspection.HostConfig.ShmSize, 128 * 1024 * 1024);
  assert.equal(inspection.HostConfig.Memory, 1536 * 1024 * 1024);
  assert.ok(inspection.NetworkSettings.Networks[network], json(inspection.NetworkSettings.Networks));
  assert.deepEqual(inspection.HostConfig.PortBindings[`${appPort}/tcp`], [{ HostIp: "127.0.0.1", HostPort: String(appPort) }]);
  assert.deepEqual(inspection.HostConfig.PortBindings["8080/tcp"], [{ HostIp: "127.0.0.1", HostPort: String(mappedPort) }]);

  const status = await inside(props, "cat /proc/self/status");
  assert.equal(hasCapability(status, 12), 1n, "NET_ADMIN from runArgs");
  assert.equal(hasCapability(status, 19), 1n, "SYS_PTRACE from capAdd");
  assert.match(status, /Seccomp:\s*0/);
  // runArgs --memory wins over hostRequirements.memory; hostRequirements.cpus sizes the VM.
  // Apple 1.7.1 gives every VM one vCPU of overhead: a default container sees 5, --cpus 2 sees 3.
  const sized = (await inside(props, "nproc && cat /proc/meminfo")).split("\n");
  assert.equal(sized[0], "7");
  const memory = memTotalGiB(sized.join("\n"));
  assert.ok(memory > 1.2 && memory < 1.6, "MemTotal " + memory);
  assert.equal(await inside(props, "cat /mnt/ro/readme"), "shared-" + token + "\n");
  await assert.rejects(inside(props, "touch /mnt/ro/denied"));
  assert.match(await inside(props, "grep ' /mnt/scratch ' /proc/mounts"), /^tmpfs /);
  assert.match(await inside(props, "df -k /dev/shm | tail -1"), /\s131072\s/);
  assert.equal(await inside(props, "sudo sh -c 'echo cached > /mnt/cache/proof' && cat /mnt/cache/proof"), "cached\n");
  const cacheVolume = inspection.Mounts.find(mount => mount.Destination === "/mnt/cache");
  assert.equal(cacheVolume.Type, "volume");
  assert.equal(cacheVolume.Name.length, "dockair-cache-".length + 52);
  assert.notEqual(await inside(props, "getent hosts dockair-host | cut -d' ' -f1"), "");
  assert.notEqual(await inside(props, "cat /proc/1/comm"), "sh\n", "init runs as PID 1");
  // Apple publishes the host side itself, so a connection proves the appPort binding.
  await reaches(appPort);
  await reaches(mappedPort);
  console.log("Image config: env, users, workspace, mounts, runArgs, security, ports and variables verified.");

  // Lifecycle: reuse, restart, run-user-commands, set-up, TTY exec and waitFor.
  assert.equal((await up(props)).containerId, first.containerId);
  lines = await lifecycle();
  assert.deepEqual(lines.slice(7), ["initialize", "postAttach"]);
  await docker(["stop", "-t", "1", first.containerId]);
  assert.equal((await up(props)).containerId, first.containerId);
  lines = await lifecycle();
  assert.deepEqual(lines.slice(9), ["initialize", "postStart", "postAttach"]);
  await dev(props, "run-user-commands");
  await execute(process.execPath, [cli, "set-up", "--container-id", first.containerId,
    "--user-data-folder", join(root, "client-data")], opts);
  lines = await lifecycle();
  assert.equal(count(lines, "onCreate secret-" + token), 1);
  assert.equal(count(lines, "postCreate-a") + count(lines, "postCreate-b"), 2);
  assert.equal(count(lines, "postStart"), 2);
  // Give the CLI a real terminal so `devcontainer exec` takes its PTY path (macOS `script` needs a TTY stdin).
  const tty = await execute("python3", ["-I", "-c", "import pty, sys; pty.spawn(sys.argv[1:])", process.execPath, cli,
    "exec", "--workspace-folder", props, "--user-data-folder", join(root, "client-data"), "tty"],
  { ...opts, cwd: props });
  assert.match(tty.stdout, /\/dev\/pts\/\d+/);
  const replaced = await up(props, ["--remove-existing-container", "--skip-non-blocking-commands"]);
  assert.notEqual(replaced.containerId, first.containerId);
  lines = await lifecycle();
  assert.deepEqual(lines.slice(-3), ["initialize", "onCreate ", "updateContent"]);
  console.log("Lifecycle: hooks in every form ran once per create, postStart after restart, waitFor stopped early.");
  for (const id of await owned()) await docker(["rm", "-f", "-v", id]);

  // 2. Dockerfile config with a syntax directive, target, args, a Feature's metadata and VM sizing.
  const build = join(root, "build");
  await write(join(build, ".devcontainer/Dockerfile"), [
    "# syntax=docker/dockerfile:1", `FROM ${base} AS base`, "ARG DOCKAIR_ARG=unset",
    "RUN echo \"$DOCKAIR_ARG\" > /etc/dockair-arg", "FROM base AS dev", "RUN echo dev > /etc/dockair-stage",
    "FROM base AS other", "RUN echo other > /etc/dockair-stage",
  ].join("\n") + "\n");
  await feature(join(build, ".devcontainer/features"), "meta", {
    capAdd: ["SYS_PTRACE"], securityOpt: ["seccomp=unconfined"], init: true, privileged: false,
    entrypoint: "/usr/local/share/dockair-meta-entry.sh",
    mounts: [{ source: "dockair-feature-${devcontainerId}", target: "/var/lib/dockair-feature", type: "volume" }],
    postCreateCommand: "touch /tmp/dockair-feature-postcreate",
  });
  await write(join(build, ".devcontainer/devcontainer.json"), json({
    build: { dockerfile: "Dockerfile", context: ".", target: "dev", args: { DOCKAIR_ARG: "arg-" + token } },
    features: { "./features/meta": {} }, overrideFeatureInstallOrder: ["./features/meta"],
    runArgs: ["--label=" + owner + "=" + token], remoteUser: "vscode",
    hostRequirements: { memory: "5gb" },
  }));
  const built = await up(build);
  assert.equal(await inside(build, "cat /etc/dockair-arg /etc/dockair-stage"), "arg-" + token + "\ndev\n");
  assert.equal(await inside(build, "dockair-meta && printf %s \"$DOCKAIR_FEATURE_META\""), "meta-" + token + "\n" + token);
  assert.equal(await inside(build, "test -e /tmp/dockair-entrypoint-ran && test -e /tmp/dockair-feature-postcreate && echo ok"), "ok\n");
  assert.match(await inside(build, "grep ' /var/lib/dockair-feature ' /proc/mounts"), /dockair-feature|\/var\/lib/);
  const buildStatus = await inside(build, "cat /proc/self/status");
  assert.equal(hasCapability(buildStatus, 19), 1n);
  assert.match(buildStatus, /Seccomp:\s*0/);
  const builtMemory = memTotalGiB(await inside(build, "cat /proc/meminfo"));
  assert.ok(builtMemory > 4.6 && builtMemory < 5.1, "hostRequirements.memory above the minimum: " + builtMemory);
  const [builtInspection] = JSON.parse(await docker(["inspect", built.containerId]));
  assert.match(builtInspection.Config.Image, /^vsc-build-[0-9a-f]{64}(-features)?(:latest)?$/);
  assert.equal(builtInspection.HostConfig.Memory, 0);
  const featureVolume = builtInspection.Mounts.find(mount => mount.Destination === "/var/lib/dockair-feature");
  assert.equal(featureVolume.Name.length, "dockair-feature-".length + 52);
  console.log("Dockerfile config: syntax directive, target, args, Feature metadata and hostRequirements sizing verified.");
  for (const id of await owned()) await docker(["rm", "-f", "-v", id]);

  // 3. Compose config with two files, runServices, a Feature built through Bake and a long volume name.
  const compose = join(root, "compose");
  await write(join(compose, ".devcontainer/compose.yml"), [
    "services:", "  app:", `    image: ${base}`, `    labels: { ${owner}: "${token}" }`,
    "    volumes: [\"..:/workspaces/compose:cached\"]",
    "  sidecar:", "    image: alpine:3.22", "    command: [\"sleep\", \"infinity\"]", `    labels: { ${owner}: "${token}" }`,
  ].join("\n") + "\n");
  await write(join(compose, ".devcontainer/unused.yml"), [
    "services:", "  unused:", "    image: alpine:3.22", "    command: [\"sleep\", \"infinity\"]",
    `    labels: { ${owner}: "${token}" }`,
  ].join("\n") + "\n");
  await feature(join(compose, ".devcontainer/features"), "tool");
  await write(join(compose, ".devcontainer/devcontainer.json"), json({
    dockerComposeFile: ["compose.yml", "unused.yml"], service: "app", runServices: ["app", "sidecar"],
    workspaceFolder: "/workspaces/compose", features: { "./features/tool": {} },
    mounts: [{ type: "volume", source: "dockair-compose-${devcontainerId}", target: "/mnt/compose" }],
    capAdd: ["SYS_PTRACE"], securityOpt: ["seccomp=unconfined"], init: true, remoteUser: "vscode",
    overrideCommand: true, shutdownAction: "stopCompose", containerEnv: { DOCKAIR_COMPOSE: "compose-" + token },
  }));
  const composed = await up(compose);
  assert.equal(await inside(compose, "dockair-tool && printf '%s|%s' \"$DOCKAIR_COMPOSE\" \"$PWD\""),
    "tool-" + token + "\ncompose-" + token + "|/workspaces/compose");
  assert.notEqual(await inside(compose, "getent hosts sidecar | cut -d' ' -f1"), "");
  assert.match(await inside(compose, "cat /proc/self/status"), /Seccomp:\s*0/);
  const [app] = JSON.parse(await docker(["inspect", composed.containerId]));
  const project = app.Config.Labels["com.docker.compose.project"];
  assert.equal(project, composeProject);
  const services = (await docker(["ps", "--filter", "label=com.docker.compose.project=" + project,
    "--format", "{{.Label \"com.docker.compose.service\"}}"])).split("\n").filter(Boolean).sort();
  assert.deepEqual(services, ["app", "sidecar"]);
  const composeVolume = app.Mounts.find(mount => mount.Destination === "/mnt/compose");
  assert.ok(composeVolume.Name.length > 63, composeVolume.Name);
  console.log("Compose config: two files, runServices, Bake-built Feature, sibling DNS and a "
    + composeVolume.Name.length + "-character volume verified.");
  for (const id of (await docker(["ps", "-aq", "--filter", "label=com.docker.compose.project=" + project]))
    .split(/\s+/).filter(Boolean)) await docker(["rm", "-f", "-v", id]);
  for (const volume of (await docker(["volume", "ls", "-q", "--filter", "label=com.docker.compose.project=" + project]))
    .split(/\s+/).filter(Boolean)) await docker(["volume", "rm", volume]);
  for (const id of (await docker(["network", "ls", "-q", "--filter", "label=com.docker.compose.project=" + project]))
    .split(/\s+/).filter(Boolean)) await docker(["network", "rm", id]);

  // 4. An amd64-only image runs under Rosetta. As with Docker on Apple Silicon, a Feature build
  // from it targets linux/arm64 and BuildKit finds no matching manifest.
  const amd64 = join(root, "amd64");
  await write(join(amd64, ".devcontainer/devcontainer.json"), json({
    image: "amd64/alpine:3.22", runArgs: ["--label=" + owner + "=" + token],
  }));
  await up(amd64);
  assert.equal(await inside(amd64, "uname -m"), "x86_64\n");
  // A Dev Container that states no size gets DockAir's 4 GiB minimum instead of Apple's 1 GiB.
  const minimum = memTotalGiB(await inside(amd64, "cat /proc/meminfo"));
  assert.ok(minimum > 3.6 && minimum < 4.1, "Dev Container minimum: " + minimum);
  await feature(join(amd64, ".devcontainer/features"), "probe");
  await write(join(amd64, ".devcontainer/devcontainer.json"), json({
    image: "amd64/alpine:3.22", features: { "./features/probe": {} }, runArgs: ["--label=" + owner + "=" + token],
  }));
  await assert.rejects(dev(amd64, "build"), error => /no match for platform/.test(String(error.stderr)));
  console.log("amd64-only image: runs x86_64 under Rosetta; a Feature build needs an arm64 base, as on Docker.");
} finally {
  // Each removal stands alone, so one failure cannot leave the rest of the inventory behind.
  const attempt = async args => docker(args).catch(error => console.error("cleanup: " + error.message));
  const listed = async args => (await docker(args).catch(() => "")).split(/\s+/).filter(Boolean);
  try {
    const project = "label=com.docker.compose.project=" + composeProject;
    for (const id of [...await owned(), ...await listed(["ps", "-aq", "--filter", project])]) {
      await attempt(["rm", "-f", "-v", id]);
    }
    for (const id of await listed(["network", "ls", "-q", "--filter", project])) await attempt(["network", "rm", id]);
    for (const network of networks) await docker(["network", "rm", network]).catch(() => {});
    for (const volume of await listed(["volume", "ls", "-q"])) {
      if (/dockair-(cache|feature|compose)-/.test(volume)) await attempt(["volume", "rm", volume]);
    }
    // Only images this run built or pulled: the Feature builds and the amd64-only base.
    if (before) {
      for (const image of await images().catch(() => new Set())) {
        if (!before.has(image) && (image.startsWith("vsc-") || image === "amd64/alpine:3.22")) {
          await attempt(["image", "rm", image]);
        }
      }
    }
  } finally {
    await gateway("stop");
  }
}
console.log("devcontainers-property-matrix-ok");
